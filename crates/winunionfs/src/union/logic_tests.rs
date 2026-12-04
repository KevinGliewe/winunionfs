//! Unit tests of the union logic on real branch folders (ISSUE-17): lookup, branch priority,
//! whiteouts, opaque markers, copy-up and rename planning. They need no WinFsp and no mount.
//!
//! Each test makes its own branches in a new folder below the temp folder: `up` (the writable
//! upper branch), `lo1` and `lo2` (the lower branches, in this priority order). The merged view
//! is read through `list_dir` and `lookup`, as the WinFsp callbacks of `fs.rs` read it.

use super::*;
use std::collections::BTreeMap;
use std::os::windows::fs::{FileExt, OpenOptionsExt};
use std::path::PathBuf;

static LAB_NO: AtomicU32 = AtomicU32::new(0);

struct Lab {
    root: PathBuf,
}
impl Lab {
    fn new() -> Lab {
        let n = LAB_NO.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!("winunionfs-logic-{}-{}", std::process::id(), n));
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
    fn read(&self, branch: &str, rel: &str) -> String {
        std::fs::read_to_string(self.path(branch, rel)).unwrap()
    }
    /// The marker file `.unionfs\REL<tag>` of the upper branch exists.
    fn marker(&self, rel: &str, tag: &str) -> bool {
        self.path("up", &format!("{META_DIR}\\{rel}{tag}")).exists()
    }
    fn branch(&self, d: &str, rw: bool) -> Branch {
        Branch { root: crate::cli::full_branch_path(self.root.join(d).to_str().unwrap()).unwrap(), rw }
    }
    /// A mount of up, lo1, lo2 (the markers are loaded), without the lookup cache.
    fn mount(&self) -> Union {
        self.mount_with(false)
    }
    fn mount_with(&self, cache_on: bool) -> Union {
        let u = Union::new(vec![self.branch("up", true), self.branch("lo1", false), self.branch("lo2", false)], 60_000, cache_on);
        u.load_whiteouts();
        u
    }
    /// A mount without a writable branch (no `--rw`): all branches are read only.
    fn mount_read_only(&self) -> Union {
        Union::new(vec![self.branch("up", false), self.branch("lo1", false), self.branch("lo2", false)], 60_000, false)
    }
}
impl Drop for Lab {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// The merged view: every visible path with its winning branch and content ("<dir>" for folders).
fn view(u: &Union) -> BTreeMap<String, (usize, String)> {
    fn walk(u: &Union, dir: &[u16], out: &mut BTreeMap<String, (usize, String)>) {
        let mut ents: Vec<(W, usize, bool)> = Vec::new();
        u.list_dir(dir, &w("*"), |e, b| {
            ents.push((e.name.to_vec(), b, e.data.is_dir()));
            true
        });
        for (name, b, is_dir) in ents {
            let child = wstr::child(dir, &name);
            let key = wstr::s(&child);
            assert!(!out.contains_key(&key), "{key} is listed twice");
            if is_dir {
                out.insert(key, (b, "<dir>".into()));
                walk(u, &child, out);
            } else {
                let data = std::fs::read_to_string(wstr::s(&u.real_of(b, &child))).unwrap();
                out.insert(key, (b, data));
            }
        }
    }
    let mut v = BTreeMap::new();
    walk(u, &w("\\"), &mut v);
    v
}
fn names(u: &Union, dir: &str) -> Vec<String> {
    let mut v = Vec::new();
    u.list_dir(&w(dir), &w("*"), |e, _| {
        v.push(wstr::s(e.name));
        true
    });
    v.sort();
    v
}
fn entry(b: usize, s: &str) -> (usize, String) {
    (b, s.to_string())
}
fn hit(u: &Union, p: &str) -> Hit {
    u.lookup(&w(p)).unwrap_or_else(|| panic!("{p} is not visible"))
}
fn node(u: &Union, p: &str, handle: bool) -> Arc<Node> {
    u.acquire_node(&w(p), &[], &hit(u, p), handle, false).unwrap()
}
fn del(u: &Union, p: &str) -> R<()> {
    let n = node(u, p, false);
    let r = u.delete_node(&n);
    u.release_node(&n);
    r
}
fn create(u: &Union, p: &str, is_dir: bool, attrs: u32) -> R<()> {
    let g = u.lock_meta();
    u.create_entry(&g, &w(p), is_dir, attrs, None).map(drop)
}
/// 0 for success, the NTSTATUS of an NTSTATUS error, the Win32 code of a Win32 error, 1 for
/// another error. (`FspError::to_ntstatus` would call into the WinFsp DLL, which a unit test
/// must not need.)
fn status<T>(r: R<T>) -> u32 {
    match r {
        Ok(_) => 0,
        Err(FspError::NTSTATUS(c)) => c as u32,
        Err(FspError::WIN32(c)) => c,
        Err(_) => 1,
    }
}
/// Sets or clears the read-only attribute of a file.
fn set_ro(p: &std::path::Path, on: bool) {
    let mut perm = std::fs::metadata(p).unwrap().permissions();
    perm.set_readonly(on);
    std::fs::set_permissions(p, perm).unwrap();
}
/// Opens a file with no sharing at all, as a program that holds it exclusively.
fn hold(p: &std::path::Path) -> File {
    std::fs::OpenOptions::new().read(true).share_mode(0).open(p).unwrap()
}

// ==================================================================== lookup

/// A name is found without regard to case, and the listing shows the case stored on disk.
/// @relation(REQ-MRG-04, ISSUE-17)
#[test]
fn lookup_ignores_case_and_the_listing_keeps_the_stored_case() {
    let l = Lab::new();
    l.put("lo1", "Sub\\Mixed.TXT", "lower");
    let u = l.mount();
    let h = hit(&u, "\\SUB\\mixed.txt");
    assert_eq!(h.branch, 1);
    assert!(!h.is_dir());
    assert_eq!(h.data.size, 5);
    assert!(hit(&u, "\\sub").is_dir());
    assert_eq!(names(&u, "\\"), ["Sub"]);
    assert_eq!(names(&u, "\\sUb"), ["Mixed.TXT"]);
    assert!(u.lookup(&w("\\sub\\missing.txt")).is_none());
}

/// The root is always the root of the upper branch; the marker folder is not part of the view.
/// @relation(REQ-FMT-01, ISSUE-17)
#[test]
fn lookup_hides_the_marker_folder_and_finds_the_root() {
    let l = Lab::new();
    l.put("up", "a.txt", "u");
    let u = l.mount();
    assert!(l.exists("up", META_DIR), "the mount makes the marker folder");
    let root = hit(&u, "\\");
    assert_eq!((root.branch, root.is_dir()), (0, true));
    assert!(u.lookup(&w("\\.unionfs")).is_none());
    assert!(u.lookup(&w("\\.UNIONFS\\.copyup_TMP~")).is_none());
    assert_eq!(names(&u, "\\"), ["a.txt"], "the listing of the root does not show .unionfs");
}

/// `not_found` tells a missing name from a missing (or not a folder) parent.
/// @relation(ISSUE-17)
#[test]
fn not_found_tells_a_missing_name_from_a_missing_path() {
    let l = Lab::new();
    l.mkdir("lo1", "dir");
    l.put("lo1", "file.txt", "x");
    let u = l.mount();
    assert_eq!(status::<()>(Err(u.not_found(&w("\\nope")))), st::OBJECT_NAME_NOT_FOUND);
    assert_eq!(status::<()>(Err(u.not_found(&w("\\dir\\nope")))), st::OBJECT_NAME_NOT_FOUND);
    assert_eq!(status::<()>(Err(u.not_found(&w("\\nodir\\x")))), st::OBJECT_PATH_NOT_FOUND);
    assert_eq!(status::<()>(Err(u.not_found(&w("\\file.txt\\x")))), st::OBJECT_PATH_NOT_FOUND);
}

/// A file in a higher branch hides a folder of the same name in the branches below, and
/// everything in it: lookup finds nothing below it, and lookup and listing agree.
/// @relation(ISSUE-31, REQ-MRG-02)
#[test]
fn a_higher_file_hides_everything_below_its_name() {
    let l = Lab::new();
    l.put("up", "x", "file");
    l.put("lo1", "x\\below.txt", "lo1");
    l.mkdir("up", "y");
    l.put("lo1", "y", "file");
    l.put("lo2", "y\\in-lo2.txt", "lo2");
    let u = l.mount();
    assert!(u.lookup(&w("\\x\\below.txt")).is_none());
    assert!(u.lookup(&w("\\y\\in-lo2.txt")).is_none());
    assert!(names(&u, "\\y").is_empty());
    assert_eq!(status::<()>(Err(u.not_found(&w("\\x\\below.txt")))), st::OBJECT_PATH_NOT_FOUND);
}

/// `lookup` and `lookup_with_sd` give the same answer (None, or the same branch and type).
fn both_lookups(u: &Union, p: &str) -> Option<(usize, bool)> {
    let a = u.lookup(&w(p)).map(|h| (h.branch, h.is_dir()));
    let mut buf = vec![0u8; 4096];
    let b = u.lookup_with_sd(&w(p), &mut buf).map(|(h, _)| (h.branch, h.is_dir()));
    assert_eq!(a, b, "lookup and lookup_with_sd disagree on {p}");
    a
}

/// With three branches, a file hides the branches below it at any depth and in any branch;
/// names match without regard to case; `lookup_with_sd` and the listing agree with `lookup`.
/// @relation(ISSUE-31, REQ-MRG-02, REQ-MRG-04)
#[test]
fn a_file_hides_the_lower_branches_at_any_depth() {
    let l = Lab::new();
    // upper file, folders below it in both lower branches
    l.put("up", "A", "file");
    l.put("lo1", "a\\b\\one.txt", "lo1");
    l.put("lo2", "a\\b\\c\\two.txt", "lo2");
    // the file is in the first lower branch, deeper down
    l.mkdir("up", "q");
    l.put("lo1", "Q\\R", "file in lo1");
    l.put("lo2", "q\\r\\s.txt", "lo2");
    // no upper entry at all: the first lower branch has the file
    l.put("lo1", "m", "file in lo1");
    l.put("lo2", "m\\n.txt", "lo2");
    // the file is the folder's parent in a lower branch, the listed folder is deeper
    l.mkdir("up", "a2");
    l.put("lo1", "a2\\b", "file in lo1");
    l.put("lo2", "a2\\b\\c\\d.txt", "lo2");
    // the normal case still merges: no file on the way
    l.put("lo2", "deep\\er\\x.txt", "lo2");
    l.put("lo1", "deep\\y.txt", "lo1");
    for cache in [false, true] {
        let u = l.mount_with(cache);
        for _round in 0..2 {
            for p in [
                "\\a\\b",
                "\\A\\B\\ONE.TXT",
                "\\a\\b\\c",
                "\\a\\b\\c\\two.txt",
                "\\q\\r\\s.txt",
                "\\M\\N.TXT",
                "\\a2\\b\\c",
                "\\a2\\b\\c\\d.txt",
            ] {
                assert_eq!(both_lookups(&u, p), None, "{p} (cache {cache})");
            }
            assert_eq!(both_lookups(&u, "\\a"), Some((0, false)));
            assert_eq!(both_lookups(&u, "\\q\\R"), Some((1, false)));
            assert_eq!(both_lookups(&u, "\\m"), Some((1, false)));
            assert_eq!(both_lookups(&u, "\\a2\\b"), Some((1, false)));
            assert_eq!(both_lookups(&u, "\\deep\\er\\x.txt"), Some((2, false)));
            assert_eq!(both_lookups(&u, "\\DEEP\\y.txt"), Some((1, false)));
            assert_eq!(names(&u, "\\q"), ["R"]);
            assert!(names(&u, "\\a\\b").is_empty());
            assert!(names(&u, "\\a2\\b\\c").is_empty());
            assert!(names(&u, "\\m").is_empty());
            assert_eq!(names(&u, "\\deep"), ["er", "y.txt"]);
            assert_eq!(names(&u, "\\deep\\er"), ["x.txt"]);
            // not found below a file is "path not found", as on NTFS
            assert_eq!(status::<()>(Err(u.not_found(&w("\\q\\r\\s.txt")))), st::OBJECT_PATH_NOT_FOUND);
        }
    }
}

/// The walk of `file_on_path` is cached like a listing: the second lookup in a folder that the
/// upper branch does not have finds the cached answer, and a change makes the cache stale.
/// @relation(ISSUE-31, REQ-MRG-06)
#[test]
fn the_file_check_is_cached_until_the_cache_is_made_stale() {
    let l = Lab::new();
    l.put("up", "x", "file");
    l.put("lo1", "x\\below.txt", "lo1");
    l.put("lo1", "d1\\d2\\f.txt", "lo1");
    let u = l.mount_with(true);
    assert_eq!(hit(&u, "\\d1\\d2\\f.txt").branch, 1);
    // the upper branch has no d1: the parent d1\d2 gave "path not found", the walk down
    // stopped at d1; both answers are cached
    for p in ["\\D1", "\\D1\\D2"] {
        let key: W = std::iter::once(0u16).chain(w(p)).collect();
        assert_eq!(u.path_query(&key), Some(PathState::Missing), "{p}");
    }
    assert_eq!(u.cache.read().path.len(), 2);
    assert!(u.lookup(&w("\\x\\below.txt")).is_none());
    let key: W = std::iter::once(0u16).chain(w("\\X")).collect();
    assert_eq!(u.path_query(&key), Some(PathState::File));
    // the upper file goes (directly in the branch): after the cache is stale, the folder shows
    std::fs::remove_file(l.path("up", "x")).unwrap();
    assert!(u.lookup(&w("\\x\\below.txt")).is_none(), "the cache still answers");
    u.invalidate_cache();
    assert_eq!(hit(&u, "\\x\\below.txt").branch, 1);
    assert_eq!(names(&u, "\\x"), ["below.txt"]);
    // bounded like the other caches
    for i in 0..9000 {
        u.path_store(&w(&format!("\\p{i}")), PathState::Missing, u.cache_gen());
    }
    assert!(u.cache.read().path.len() <= 8193);
    // without the cache, nothing is stored
    let u2 = l.mount_with(false);
    assert!(u2.lookup(&w("\\d1\\d2\\f.txt")).is_some());
    assert!(u2.cache.read().path.is_empty());
}

/// A whiteout of the hiding file hides the lower folder too; a folder made again on that name
/// is opaque, so the old lower content stays hidden. An opaque folder above a file hides the
/// lower branches anyway.
/// @relation(ISSUE-31, REQ-DEL-01, REQ-DEL-03)
#[test]
fn a_deleted_hiding_file_does_not_bring_back_the_folder_below() {
    let l = Lab::new();
    l.put("lo1", "w", "file in lo1");
    l.put("lo2", "w\\in.txt", "lo2");
    l.mkdir("up", "o\\f");
    l.put("lo1", "o\\f\\g.txt", "lo1");
    l.put("lo1", "o\\h.txt", "lo1");
    l.put("up", &format!("{META_DIR}\\o{OPAQUE_TAG}"), "");
    let u = l.mount();
    assert!(both_lookups(&u, "\\w\\in.txt").is_none());
    del(&u, "\\w").unwrap();
    assert!(l.marker("w", HIDE_TAG));
    assert!(both_lookups(&u, "\\w").is_none());
    assert!(both_lookups(&u, "\\w\\in.txt").is_none());
    create(&u, "\\w", true, 0).unwrap();
    assert_eq!(both_lookups(&u, "\\w"), Some((0, true)));
    assert!(both_lookups(&u, "\\w\\in.txt").is_none());
    assert!(names(&u, "\\w").is_empty());
    // the opaque folder o: nothing of lo1 below it
    assert!(both_lookups(&u, "\\o\\f\\g.txt").is_none());
    assert!(both_lookups(&u, "\\o\\h.txt").is_none());
    assert_eq!(names(&u, "\\o"), ["f"]);
    assert!(names(&u, "\\o\\f").is_empty());
}

/// Changes through a path below a hiding file fail and write nothing: no create, no copy-up,
/// no rename; a new entry in the folder that the higher branch has wins over the hidden one.
/// @relation(ISSUE-31, REQ-COW-01)
#[test]
fn nothing_is_changed_through_a_path_below_a_hiding_file() {
    let l = Lab::new();
    l.put("up", "x", "file");
    l.put("lo1", "x\\below.txt", "lo1");
    l.put("lo1", "x\\sub\\deep.txt", "lo1");
    l.mkdir("up", "y");
    l.put("lo1", "y", "file");
    l.put("lo2", "y\\in-lo2.txt", "lo2");
    let u = l.mount();
    assert_ne!(status(create(&u, "\\x\\sub\\new.txt", false, 0)), 0);
    assert_ne!(status(u.rename(&w("\\x\\below.txt"), &w("\\moved.txt"), false)), 0);
    {
        let g = u.lock_meta();
        assert_ne!(status(u.ensure_upper_path_locked(&g, &w("\\y\\in-lo2.txt"))), 0);
    }
    assert!(!l.exists("up", "moved.txt") && !l.exists("up", "y\\in-lo2.txt") && !l.exists("up", "x\\sub"));
    assert_eq!(l.read("up", "x"), "file");
    // a new file of the hidden name is an upper file, and it wins
    create(&u, "\\y\\in-lo2.txt", false, 0).unwrap();
    assert_eq!(both_lookups(&u, "\\y\\in-lo2.txt"), Some((0, false)));
    assert_eq!(names(&u, "\\y"), ["in-lo2.txt"]);
    assert_eq!(l.read("lo2", "y\\in-lo2.txt"), "lo2");
}

/// A small, fixed random generator (xorshift64), so the property test needs no extra crate.
struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
}
/// One branch of a generated layout: a name (lower case) is a file or a folder.
enum Ent {
    File,
    Dir(BTreeMap<String, Ent>),
}
fn gen_dir(r: &mut Rng, depth: usize) -> BTreeMap<String, Ent> {
    let mut m = BTreeMap::new();
    for n in ["a", "b", "c"] {
        match r.below(8) {
            0..=3 => {}
            4 | 5 => {
                m.insert(n.to_string(), Ent::File);
            }
            _ if depth < 3 => {
                m.insert(n.to_string(), Ent::Dir(gen_dir(r, depth + 1)));
            }
            _ => {
                m.insert(n.to_string(), Ent::File);
            }
        }
    }
    m
}
/// A name in upper or lower case, at random.
fn some_case(r: &mut Rng, n: &str) -> String {
    if r.below(2) == 0 { n.to_uppercase() } else { n.to_string() }
}
fn write_dir(l: &Lab, r: &mut Rng, branch: &str, rel: &str, m: &BTreeMap<String, Ent>) {
    for (n, e) in m {
        let p = format!("{rel}\\{}", some_case(r, n));
        match e {
            Ent::File => l.put(branch, &p, branch),
            Ent::Dir(sub) => {
                l.mkdir(branch, &p);
                write_dir(l, r, branch, &p, sub);
            }
        }
    }
}
/// The model of the merged view: a folder's children come from the branches that have the
/// folder, in priority order, up to the first branch that has a file of that name (or above).
/// The first branch that has a child name wins it. Result: path -> (branch, is folder).
fn model(dirs: &[(usize, &BTreeMap<String, Ent>)], path: &str, out: &mut BTreeMap<String, (usize, bool)>) {
    let mut all: Vec<&String> = dirs.iter().flat_map(|(_, m)| m.keys()).collect();
    all.sort();
    all.dedup();
    for n in all {
        let p = format!("{path}\\{n}");
        let (wb, we) = dirs.iter().find_map(|(b, m)| m.get(n).map(|e| (*b, e))).unwrap();
        let Ent::Dir(_) = we else {
            out.insert(p, (wb, false));
            continue;
        };
        out.insert(p.clone(), (wb, true));
        let mut sub: Vec<(usize, &BTreeMap<String, Ent>)> = Vec::new();
        for (b, m) in dirs {
            match m.get(n) {
                Some(Ent::Dir(s)) => sub.push((*b, s)),
                Some(Ent::File) => break,
                None => {}
            }
        }
        model(&sub, &p, out);
    }
}

/// Property test: on random small layouts of three branches (a fixed seed), `lookup`,
/// `lookup_with_sd` and `list_dir` agree with the model, for every path of up to four names
/// (also paths that do not exist), in random letter case, with and without the cache.
/// @relation(ISSUE-31, REQ-MRG-01, REQ-MRG-02, REQ-MRG-04)
#[test]
fn lookup_and_listing_agree_with_the_model_on_random_layouts() {
    let mut r = Rng(0x5eed_0031_u64);
    let mut paths: Vec<String> = vec![String::new()];
    for _ in 0..4 {
        let more: Vec<String> = paths.iter().flat_map(|p| ["a", "b", "c"].map(|n| format!("{p}\\{n}"))).collect();
        paths.extend(more);
    }
    paths.retain(|p| !p.is_empty());
    for layout in 0..50 {
        let l = Lab::new();
        let trees: Vec<BTreeMap<String, Ent>> = (0..3).map(|_| gen_dir(&mut r, 1)).collect();
        for (b, t) in ["up", "lo1", "lo2"].iter().zip(&trees) {
            write_dir(&l, &mut r, b, "", t);
        }
        let mut want = BTreeMap::new();
        let roots: Vec<(usize, &BTreeMap<String, Ent>)> = trees.iter().enumerate().collect();
        model(&roots, "", &mut want);
        for cache in [false, true] {
            let u = l.mount_with(cache);
            for p in &paths {
                let asked = p.split('\\').map(|n| some_case(&mut r, n)).collect::<Vec<_>>().join("\\");
                assert_eq!(both_lookups(&u, &asked), want.get(p).copied(), "layout {layout}, {asked}, cache {cache}");
            }
            let dirs = std::iter::once("\\".to_string()).chain(want.iter().filter(|(_, v)| v.1).map(|(k, _)| k.clone()));
            for d in dirs {
                let mut got: Vec<(String, usize)> = Vec::new();
                u.list_dir(&w(&d), &w("*"), |e, b| {
                    got.push((wstr::s(e.name).to_lowercase(), b));
                    true
                });
                got.sort();
                let pre = if d == "\\" { "\\".to_string() } else { format!("{d}\\") };
                let exp: Vec<(String, usize)> = want
                    .iter()
                    .filter(|(k, _)| k.starts_with(&pre) && !k[pre.len()..].contains('\\'))
                    .map(|(k, v)| (k[pre.len()..].to_string(), v.0))
                    .collect();
                assert_eq!(got, exp, "layout {layout}, listing of {d}, cache {cache}");
            }
        }
    }
}

/// Folders of the same name in several branches are merged at every depth, each name once.
/// @relation(REQ-MRG-01, REQ-MRG-03, ISSUE-17)
#[test]
fn listing_merges_folders_at_every_depth_and_shows_each_name_once() {
    let l = Lab::new();
    l.put("up", "a\\b\\c\\same.txt", "up");
    l.put("lo1", "A\\B\\C\\SAME.TXT", "lo1");
    l.put("lo1", "a\\b\\c\\l1.txt", "lo1");
    l.put("lo2", "a\\b\\c\\l2.txt", "lo2");
    l.put("lo2", "a\\b\\only2\\x.txt", "lo2");
    let u = l.mount();
    let v = view(&u);
    let expect: BTreeMap<String, (usize, String)> = [
        ("\\a", entry(0, "<dir>")),
        ("\\a\\b", entry(0, "<dir>")),
        ("\\a\\b\\c", entry(0, "<dir>")),
        ("\\a\\b\\c\\same.txt", entry(0, "up")),
        ("\\a\\b\\c\\l1.txt", entry(1, "lo1")),
        ("\\a\\b\\c\\l2.txt", entry(2, "lo2")),
        ("\\a\\b\\only2", entry(2, "<dir>")),
        ("\\a\\b\\only2\\x.txt", entry(2, "lo2")),
    ]
    .into_iter()
    .map(|(k, v)| (k.to_string(), v))
    .collect();
    assert_eq!(v, expect);
}

/// The listing takes a name pattern, and the callback can stop it.
/// @relation(REQ-MRG-01)
#[test]
fn listing_takes_a_pattern_and_can_be_stopped() {
    let l = Lab::new();
    l.put("up", "a.txt", "");
    l.put("lo1", "b.txt", "");
    l.put("lo2", "c.log", "");
    let u = l.mount();
    let mut got = Vec::new();
    u.list_dir(&w("\\"), &w("*.txt"), |e, b| {
        got.push((wstr::s(e.name), b));
        true
    });
    got.sort();
    assert_eq!(got, [("a.txt".to_string(), 0), ("b.txt".to_string(), 1)]);
    let mut calls = 0;
    u.list_dir(&w("\\"), &w("*"), |_, _| {
        calls += 1;
        false
    });
    assert_eq!(calls, 1, "the listing stops when the callback returns false");
    assert!(u.dir_has_visible_children(&w("\\")));
}

/// The lookup cache answers from a stored listing until the cache is made stale; a name that
/// the listing does not hold is known to be absent. The cache is bounded.
/// @relation(REQ-MRG-06, ISSUE-17)
#[test]
fn lookup_cache_answers_until_it_is_made_stale() {
    let l = Lab::new();
    l.put("lo1", "d\\cached.txt", "12345");
    l.put("lo1", "d\\late.txt", "x");
    let u = l.mount_with(true);
    let data = hit(&u, "\\d\\cached.txt").data;
    let mut listing: HashMap<W, (usize, AttrData)> = HashMap::default();
    listing.insert(upper(&w("cached.txt")), (1, data));
    u.cache_store(upper(&w("\\d")), listing, u.cache_gen());
    std::fs::remove_file(l.path("lo1", "d\\cached.txt")).unwrap();
    // the cache wins over the disk while it is fresh
    let h = hit(&u, "\\d\\CACHED.TXT");
    assert_eq!((h.branch, h.data.size), (1, 5));
    assert!(u.lookup(&w("\\d\\late.txt")).is_none(), "a name missing from the cached listing is absent");
    u.invalidate_cache();
    assert!(u.lookup(&w("\\d\\cached.txt")).is_none());
    assert_eq!(hit(&u, "\\d\\late.txt").branch, 1);
    // a listing stored with an old generation is never used
    let mut old: HashMap<W, (usize, AttrData)> = HashMap::default();
    old.insert(upper(&w("ghost.txt")), (1, data));
    u.cache_store(upper(&w("\\d")), old, u.cache_gen() - 1);
    assert!(u.lookup(&w("\\d\\ghost.txt")).is_none());
    // bounded: more than 512 folders empty the cache
    for i in 0..600 {
        u.cache_store(upper(&w(&format!("\\x{i}"))), HashMap::default(), u.cache_gen());
    }
    assert!(u.cache.read().dir.len() <= 513);
    // without the cache, nothing is stored
    let u2 = l.mount_with(false);
    u2.cache_store(upper(&w("\\d")), HashMap::default(), u2.cache_gen());
    assert!(u2.cache.read().dir.is_empty());
}

/// `lookup_with_sd` finds the same branch as `lookup` and reads the security descriptor of the
/// winning entry; a buffer that is too small gets the needed size. With a cached listing, the
/// descriptor is cached too.
/// @relation(REQ-MRG-02, ISSUE-17)
#[test]
fn lookup_with_sd_reads_the_descriptor_of_the_winning_branch() {
    let l = Lab::new();
    l.put("up", "both.txt", "up");
    l.put("lo1", "both.txt", "lo1");
    l.put("lo2", "low.txt", "lo2");
    let u = l.mount_with(true);
    let mut buf = vec![0u8; 8192];
    for (p, b) in [("\\both.txt", 0), ("\\LOW.TXT", 2), ("\\", 0)] {
        let (h, out) = u.lookup_with_sd(&w(p), &mut buf).unwrap_or_else(|| panic!("{p}"));
        assert_eq!(h.branch, b, "{p}");
        assert!(matches!(out, SdOut::Len(n) if n > 0), "{p}");
    }
    let mut tiny = [0u8; 4];
    let (_, out) = u.lookup_with_sd(&w("\\low.txt"), &mut tiny).unwrap();
    let need = match out {
        SdOut::TooSmall(n) => n,
        _ => panic!("a 4-byte buffer must be too small"),
    };
    assert!(need > 4);
    assert!(u.lookup_with_sd(&w("\\missing.txt"), &mut buf).is_none());
    assert!(u.lookup_with_sd(&w("\\.unionfs"), &mut buf).is_none());
    // without the caches: the same answers, nothing is stored; a whiteout hides the lower entry
    let plain = l.mount();
    let (h, _) = plain.lookup_with_sd(&w("\\both.txt"), &mut buf).unwrap();
    assert_eq!(h.branch, 0);
    assert!(plain.cache.read().sd.is_empty());
    l.put("lo2", "gone.txt", "lo2");
    del(&plain, "\\gone.txt").unwrap();
    assert!(plain.lookup_with_sd(&w("\\gone.txt"), &mut buf).is_none());
    drop(plain);
    // the same through the path based call
    assert!(matches!(get_sd(&u.real_of(2, &w("\\low.txt")), &mut buf), SdOut::Len(n) if n == need));
    assert!(matches!(get_sd(&u.real_of(2, &w("\\low.txt")), &mut tiny), SdOut::TooSmall(n) if n == need));
    assert!(matches!(get_sd(&u.real_of(2, &w("\\missing.txt")), &mut buf), SdOut::Err(_)));

    // with a cached listing, the second call answers from the descriptor cache
    let data = hit(&u, "\\low.txt").data;
    let mut listing: HashMap<W, (usize, AttrData)> = HashMap::default();
    listing.insert(upper(&w("low.txt")), (2, data));
    listing.insert(upper(&w("both.txt")), (0, hit(&u, "\\both.txt").data));
    u.cache_store(vec![BS], listing, u.cache_gen());
    let (h, _) = u.lookup_with_sd(&w("\\low.txt"), &mut buf).unwrap();
    assert_eq!(h.branch, 2);
    std::fs::remove_file(l.path("lo2", "low.txt")).unwrap();
    let (h, out) = u.lookup_with_sd(&w("\\low.txt"), &mut buf).expect("answered from the caches");
    assert_eq!(h.branch, 2);
    assert!(matches!(out, SdOut::Len(n) if n == need));
    let (_, out) = u.lookup_with_sd(&w("\\low.txt"), &mut tiny).unwrap();
    assert!(matches!(out, SdOut::TooSmall(n) if n == need));
    assert!(u.lookup_with_sd(&w("\\new.txt"), &mut buf).is_none(), "absent in the cached listing");
    // the descriptor cache is bounded
    for i in 0..8200 {
        u.sd_store(&w(&format!("\\\\?\\Z:\\{i}")), &[1, 2, 3], u.cache_gen());
    }
    assert!(u.cache.read().sd.len() <= 8193);
}

/// The file information of a node: from the path, from its handle, for a folder from the
/// merged view, and FILE_DELETED for a deleted file whose name is gone.
/// @relation(REQ-MRG-02, ISSUE-17)
#[test]
fn node_info_follows_the_winning_entry() {
    let l = Lab::new();
    l.put("lo1", "f.txt", "123456789");
    l.mkdir("lo2", "dir");
    let u = l.mount();
    let n = node(&u, "\\f.txt", false);
    let fi = u.node_info(&n).unwrap();
    assert_eq!((fi.file_size, fi.allocation_size, fi.index_number), (9, 4096, n.index));
    u.ensure_handle(&n).unwrap();
    assert!(n.st.read().file.is_some());
    assert_eq!(u.node_info(&n).unwrap().file_size, 9, "the same through the handle");
    let d = node(&u, "\\dir", false);
    assert!(d.is_dir);
    u.ensure_handle(&d).unwrap();
    assert!(d.st.read().file.is_none(), "a folder node has no backing handle");
    let di = u.node_info(&d).unwrap();
    assert_ne!(di.file_attributes & win::FILE_ATTRIBUTE_DIRECTORY, 0);
    let n2 = node(&u, "\\f.txt", false);
    assert!(Arc::ptr_eq(&n, &n2), "one node per union path");
    u.release_node(&n2);
    // a deleted lower node is not copied up any more
    u.delete_node(&n).unwrap();
    assert_eq!(status(u.ensure_upper(&n, true)), st::FILE_DELETED);
    u.release_node(&n);
    // a deleted upper node without a handle: its path is gone
    l.put("up", "g.txt", "g");
    let g = node(&u, "\\g.txt", false);
    u.delete_node(&g).unwrap();
    assert_eq!(status(u.node_info(&g)), st::FILE_DELETED);
    assert_eq!(status(u.ensure_handle(&g)), st::FILE_DELETED);
    assert_eq!(status(u.ensure_writable(&g)), st::FILE_DELETED);
    assert_eq!(status(u.ensure_upper(&g, true)), st::FILE_DELETED);
    u.release_node(&g);
    // a folder node whose folder is gone still answers (as a folder)
    std::fs::remove_dir(l.path("lo2", "dir")).unwrap();
    let di = u.node_info(&d).unwrap();
    assert_eq!(di.file_attributes, win::FILE_ATTRIBUTE_DIRECTORY);
    u.release_node(&d);
}

// ==================================================================== branch priority

/// The upper branch wins over the lower ones, and a lower branch over the ones after it.
/// @relation(REQ-MRG-02, REQ-MRG-05, ISSUE-17)
#[test]
fn branch_priority_is_the_command_line_order() {
    let l = Lab::new();
    for (b, s) in [("up", "U"), ("lo1", "L1"), ("lo2", "L2")] {
        l.put(b, "all.txt", s);
    }
    l.put("lo1", "low.txt", "L1");
    l.put("lo2", "LOW.TXT", "L2");
    l.put("lo2", "only2.txt", "L2");
    let u = l.mount();
    assert_eq!(hit(&u, "\\all.txt").branch, 0);
    assert_eq!(hit(&u, "\\low.txt").branch, 1);
    assert_eq!(hit(&u, "\\only2.txt").branch, 2);
    let v = view(&u);
    assert_eq!(v["\\all.txt"], entry(0, "U"));
    assert_eq!(v["\\low.txt"], entry(1, "L1"), "the listing takes the entry (and its case) of the winner");
    assert_eq!(v["\\only2.txt"], entry(2, "L2"));
    assert_eq!(v.len(), 3);
}

/// An entry hides the entries of the same name in the branches after it, also when the type
/// differs: an upper file hides a lower folder, an upper folder hides a lower file.
/// @relation(REQ-MRG-02, ISSUE-17)
#[test]
fn a_higher_entry_hides_a_lower_entry_of_another_type() {
    let l = Lab::new();
    l.put("up", "x", "file");
    l.put("lo1", "x\\below.txt", "hidden");
    l.put("up", "y\\in-up.txt", "up");
    l.put("lo1", "y", "a lower file");
    l.put("lo2", "y\\in-lo2.txt", "lo2");
    let u = l.mount();
    let x = hit(&u, "\\x");
    assert_eq!((x.branch, x.is_dir()), (0, false));
    assert!(names(&u, "\\x").is_empty(), "a file has no children in the view");
    let y = hit(&u, "\\y");
    assert_eq!((y.branch, y.is_dir()), (0, true));
    // the lower file y ends the merge: lo2's folder y is behind it
    assert_eq!(names(&u, "\\y"), ["in-up.txt"]);
}

/// Without a writable branch nothing is changed, and whiteouts play no part.
/// @relation(REQ-BR-01, ISSUE-17)
#[test]
fn a_union_without_a_writable_branch_changes_nothing() {
    let l = Lab::new();
    l.put("up", "a.txt", "U");
    l.put("lo1", "a.txt", "L");
    l.put("lo1", "b.txt", "L");
    // a marker in the first branch is an ordinary folder here, and has no effect
    l.put("up", &format!("{META_DIR}\\b.txt{HIDE_TAG}"), "");
    let u = l.mount_read_only();
    assert!(!u.has_rw);
    assert_eq!(hit(&u, "\\a.txt").branch, 0);
    assert_eq!(hit(&u, "\\b.txt").branch, 1);
    let n = node(&u, "\\a.txt", true);
    assert!(!n.st.read().writable, "the first branch is opened for reading only");
    assert_eq!(status(u.ensure_upper(&n, true)), st::MEDIA_WRITE_PROTECTED);
    assert_eq!(status(u.delete_node(&n)), st::MEDIA_WRITE_PROTECTED);
    u.request_delete(&n, true);
    assert_eq!(n.st.read().intent, 0);
    u.release_node(&n);
    assert_eq!(status(u.rename(&w("\\a.txt"), &w("\\c.txt"), false)), st::MEDIA_WRITE_PROTECTED);
    assert_eq!((l.read("up", "a.txt"), l.exists("up", "c.txt")), ("U".to_string(), false));
}

// ==================================================================== whiteouts

/// Deleting a lower file writes its whiteout; the lower file stays, the name is gone, also after
/// a new mount.
/// @relation(REQ-DEL-01, REQ-DEL-04, REQ-BR-01, ISSUE-17)
#[test]
fn deleting_a_lower_file_writes_a_whiteout() {
    let l = Lab::new();
    l.put("lo1", "sub\\gone.txt", "L1");
    l.put("lo2", "sub\\gone.txt", "L2");
    l.put("lo1", "sub\\stays.txt", "L1");
    let u = l.mount();
    del(&u, "\\sub\\GONE.txt").unwrap();
    assert!(u.lookup(&w("\\sub\\gone.txt")).is_none(), "no lower branch may show it");
    assert_eq!(names(&u, "\\sub"), ["stays.txt"]);
    assert!(l.marker("sub\\GONE.txt", HIDE_TAG), "the marker has the path as the program gave it");
    assert!(l.exists("lo1", "sub\\gone.txt") && l.exists("lo2", "sub\\gone.txt"), "lower branches are not changed");
    assert!(!l.exists("up", "sub\\gone.txt"));
    let u2 = l.mount();
    assert!(u2.lookup(&w("\\sub\\gone.txt")).is_none());
    assert_eq!(names(&u2, "\\sub"), ["stays.txt"]);
}

/// Deleting a name that only the upper branch has writes no marker; deleting a name in both
/// removes the upper entry and writes the whiteout.
/// @relation(REQ-DEL-01, REQ-DEL-05, ISSUE-17)
#[test]
fn a_whiteout_is_written_only_when_a_lower_branch_shows_the_name() {
    let l = Lab::new();
    l.put("up", "uponly.txt", "U");
    l.put("up", "both.txt", "U");
    l.put("lo2", "both.txt", "L2");
    let u = l.mount();
    del(&u, "\\uponly.txt").unwrap();
    assert!(!l.exists("up", "uponly.txt"));
    assert!(!l.marker("uponly.txt", HIDE_TAG));
    del(&u, "\\both.txt").unwrap();
    assert!(!l.exists("up", "both.txt"));
    assert!(l.marker("both.txt", HIDE_TAG));
    assert!(view(&u).is_empty());
    assert!(u.hidden_exact(&w("BOTH.TXT")));
}

/// A whiteout of a folder hides everything below it; the markers below it are not needed any
/// more and are removed. A folder that still shows children is not deleted.
/// @relation(REQ-DEL-02, REQ-DEL-05, ISSUE-17)
#[test]
fn a_folder_whiteout_hides_everything_below_it() {
    let l = Lab::new();
    l.put("lo1", "d\\a.txt", "L1");
    l.put("lo2", "d\\deep\\b.txt", "L2");
    l.put("up", "d\\u.txt", "U");
    let u = l.mount();
    assert_eq!(status(del(&u, "\\d")), st::DIRECTORY_NOT_EMPTY);
    assert_eq!(view(&u).len(), 5, "nothing changed");
    for p in ["\\d\\a.txt", "\\d\\deep\\b.txt", "\\d\\u.txt", "\\d\\deep"] {
        del(&u, p).unwrap();
    }
    assert!(l.marker("d\\a.txt", HIDE_TAG) && l.marker("d\\deep", HIDE_TAG));
    del(&u, "\\d").unwrap();
    assert!(l.marker("d", HIDE_TAG));
    assert!(!l.exists("up", &format!("{META_DIR}\\d")), "the markers below the folder are gone");
    assert!(view(&u).is_empty());
    let u2 = l.mount();
    assert!(u2.lookup(&w("\\d\\deep\\b.txt")).is_none());
    assert!(u2.lower_hidden(&w("D\\A.TXT")));
    assert_eq!(u2.wo.read().hidden.len(), 1);
}

/// When the upper entry cannot be removed, the whiteout is taken back: nothing was deleted.
/// @relation(REQ-DEL-05, REQ-CRASH-01, ISSUE-17)
#[test]
fn a_failed_delete_takes_its_whiteout_back() {
    let l = Lab::new();
    l.put("up", "busy.txt", "U");
    l.put("lo1", "busy.txt", "L");
    let u = l.mount();
    let held = hold(&l.path("up", "busy.txt"));
    let n = node(&u, "\\busy.txt", false);
    assert_ne!(status(u.delete_node(&n)), 0, "an exclusively held file cannot be deleted");
    assert!(!l.marker("busy.txt", HIDE_TAG), "the whiteout is removed again");
    assert!(!u.hidden_exact(&w("BUSY.TXT")));
    drop(held);
    assert_eq!(hit(&u, "\\busy.txt").branch, 0);
    assert!(!n.st.read().deleted);
    u.release_node(&n);
    assert_eq!(view(&u)["\\busy.txt"], entry(0, "U"));
}

/// Read-only entries in the upper branch are deleted too (the read-only attribute is cleared
/// for the delete).
/// @relation(REQ-DEL-01, REQ-COW-05)
#[test]
fn read_only_upper_entries_are_deleted() {
    let l = Lab::new();
    l.put("up", "ro.txt", "U");
    l.mkdir("up", "rodir");
    let u = l.mount();
    for p in ["ro.txt", "rodir"] {
        let real = u.real_of(0, &w(&format!("\\{p}")));
        let a = win::get_attributes(&real).unwrap();
        win::set_file_attributes(&real, a | win::FILE_ATTRIBUTE_READONLY).unwrap();
    }
    del(&u, "\\ro.txt").unwrap();
    del(&u, "\\rodir").unwrap();
    assert!(!l.exists("up", "ro.txt") && !l.exists("up", "rodir"));
}

/// A new entry on a deleted name shows only the new content; the whiteout goes away.
/// @relation(REQ-DEL-03, REQ-BR-02, ISSUE-17)
#[test]
fn a_new_file_on_a_deleted_name_shows_only_the_new_content() {
    let l = Lab::new();
    l.put("lo1", "again.txt", "OLD");
    let u = l.mount();
    del(&u, "\\again.txt").unwrap();
    create(&u, "\\AGAIN.txt", false, 0).unwrap();
    assert!(!l.marker("again.txt", HIDE_TAG));
    assert!(!u.hidden_exact(&w("AGAIN.TXT")));
    assert!(!l.marker("again.txt", OPAQUE_TAG), "a lower file needs no opaque marker");
    let h = hit(&u, "\\again.txt");
    assert_eq!((h.branch, h.data.size), (0, 0));
    assert_eq!(l.read("lo1", "again.txt"), "OLD");
    // a create on a name that is not deleted changes no marker
    create(&u, "\\plain.txt", false, win::FILE_ATTRIBUTE_HIDDEN).unwrap();
    let a = win::get_attributes(&u.real_of(0, &w("\\plain.txt"))).unwrap();
    assert_ne!(a & win::FILE_ATTRIBUTE_HIDDEN, 0, "the attributes of the create are kept");
    create(&u, "\\newdir", true, win::FILE_ATTRIBUTE_HIDDEN | win::FILE_ATTRIBUTE_DIRECTORY).unwrap();
    let a = win::get_attributes(&u.real_of(0, &w("\\newdir"))).unwrap();
    assert_ne!(a & win::FILE_ATTRIBUTE_HIDDEN, 0);
    assert_ne!(status(create(&u, "\\newdir", true, 0)), 0, "the name is taken");
}

/// A named stream is deleted in the upper copy of its file; the lower file keeps it.
/// @relation(REQ-DEL-01, REQ-COW-01, REQ-BR-01)
#[test]
fn deleting_a_named_stream_copies_the_file_up_first() {
    let l = Lab::new();
    l.put("lo1", "s.txt", "main");
    l.put("lo1", "s.txt:side", "stream");
    let u = l.mount();
    let h = hit(&u, "\\s.txt");
    let n = u.acquire_node(&w("\\s.txt:side"), &w(":side"), &h, false, false).unwrap();
    assert!(n.st.read().file.is_some(), "a stream node always has a handle");
    u.delete_node(&n).unwrap();
    u.release_node(&n);
    assert_eq!(l.read("up", "s.txt"), "main", "the main file is copied up");
    assert!(std::fs::read(l.path("up", "s.txt:side")).is_err(), "the stream is gone in upper");
    assert_eq!(l.read("lo1", "s.txt:side"), "stream", "the lower file keeps its stream");
    assert_eq!(hit(&u, "\\s.txt").branch, 0);
}

// ==================================================================== opaque markers

/// A folder made again on the name of a deleted lower folder gets an opaque marker: the old
/// lower children stay hidden, the new ones are shown, also after a new mount.
/// @relation(REQ-FMT-03, REQ-DEL-03, ISSUE-17)
#[test]
fn a_folder_made_again_over_a_deleted_lower_folder_is_opaque() {
    let l = Lab::new();
    l.put("lo1", "d\\old1.txt", "OLD");
    l.put("lo2", "d\\sub\\old2.txt", "OLD");
    let u = l.mount();
    for p in ["\\d\\old1.txt", "\\d\\sub\\old2.txt", "\\d\\sub", "\\d"] {
        del(&u, p).unwrap();
    }
    create(&u, "\\d", true, 0).unwrap();
    create(&u, "\\d\\new.txt", false, 0).unwrap();
    assert!(l.marker("d", OPAQUE_TAG));
    assert!(!l.marker("d", HIDE_TAG));
    for v in [view(&u), view(&l.mount())] {
        assert_eq!(v.keys().cloned().collect::<Vec<_>>(), ["\\d", "\\d\\new.txt"]);
    }
    let u2 = l.mount();
    assert!(u2.lookup(&w("\\d\\old1.txt")).is_none(), "the lookup sees the opaque marker too");
    assert!(u2.lookup(&w("\\d\\sub\\old2.txt")).is_none());
    assert!(!u2.dir_has_visible_children(&w("\\d\\sub")));
    // a sub folder made again below the opaque folder needs no marker of its own
    create(&u2, "\\d\\sub", true, 0).unwrap();
    assert!(!l.marker("d\\sub", OPAQUE_TAG));
    assert!(names(&u2, "\\d\\sub").is_empty());
}

/// A file on the name of a deleted lower folder also gets the opaque marker (the lower folder
/// must not come back below the name); a file on the name of a deleted lower file does not.
/// @relation(REQ-FMT-03)
#[test]
fn a_file_over_a_deleted_lower_folder_also_gets_the_opaque_marker() {
    let l = Lab::new();
    l.mkdir("lo2", "was-dir");
    let u = l.mount();
    del(&u, "\\was-dir").unwrap();
    create(&u, "\\was-dir", false, 0).unwrap();
    assert!(l.marker("was-dir", OPAQUE_TAG));
    let h = hit(&u, "\\was-dir");
    assert_eq!((h.branch, h.is_dir()), (0, false));
}

/// Deleting an opaque folder again replaces its opaque marker by a whiteout.
/// @relation(REQ-FMT-03, REQ-DEL-05, ISSUE-17)
#[test]
fn deleting_an_opaque_folder_writes_a_whiteout_and_drops_the_opaque_marker() {
    let l = Lab::new();
    l.put("lo1", "d\\old.txt", "OLD");
    let u = l.mount();
    del(&u, "\\d\\old.txt").unwrap();
    del(&u, "\\d").unwrap();
    create(&u, "\\d", true, 0).unwrap();
    assert!(l.marker("d", OPAQUE_TAG));
    del(&u, "\\d").unwrap();
    assert!(l.marker("d", HIDE_TAG));
    assert!(!l.marker("d", OPAQUE_TAG));
    assert!(u.lookup(&w("\\d")).is_none());
    assert!(!u.wo.read().opaque.contains(&w("D")));
}

/// An upper-only folder is deleted with the markers below it (left from an earlier state), and
/// its own opaque marker.
/// @relation(REQ-FMT-03, REQ-DEL-02)
#[test]
fn deleting_an_upper_only_folder_drops_its_markers() {
    let l = Lab::new();
    l.mkdir("up", "u");
    l.put("up", &format!("{META_DIR}\\u{OPAQUE_TAG}"), "");
    l.put("up", &format!("{META_DIR}\\u\\x.txt{HIDE_TAG}"), "");
    let u = l.mount();
    assert!(u.wo.read().opaque.contains(&w("U")));
    del(&u, "\\u").unwrap();
    assert!(!l.marker("u", OPAQUE_TAG) && !l.marker("u", HIDE_TAG));
    assert!(!l.exists("up", &format!("{META_DIR}\\u")));
    assert!(u.wo.read().hidden.is_empty() && u.wo.read().opaque.is_empty());
}

// ==================================================================== copy-up

/// Copy-up copies the whole lower file (data, streams, attributes, times) to the upper branch
/// under the name case on disk, with its parent folders; the lower file stays as it was.
/// @relation(REQ-COW-01, REQ-COW-04, REQ-BR-01, REQ-BR-02, ISSUE-17)
#[test]
fn copy_up_copies_the_whole_file_in_the_case_on_disk() {
    let l = Lab::new();
    l.put("lo1", "Dir\\Sub\\File.TXT", "lower data");
    l.put("lo1", "Dir\\Sub\\File.TXT:ads", "stream");
    let lo_real = w(&format!("\\\\?\\{}", l.path("lo1", "Dir\\Sub\\File.TXT").display()));
    let before = win::get_attr(&lo_real).unwrap();
    let u = l.mount();
    let n = node(&u, "\\DIR\\SUB\\file.txt", true);
    assert_eq!(n.st.read().branch, 1);
    assert!(!n.st.read().writable, "a lower file is opened for reading only");
    u.ensure_upper(&n, true).unwrap();
    {
        let s = n.st.read();
        assert_eq!(s.branch, 0);
        assert!(s.writable);
        assert_eq!(wstr::s(&s.real), wstr::s(&u.real_of(0, &w("\\DIR\\SUB\\file.txt"))));
    }
    let names_on_disk = |p: &str| -> Vec<String> {
        std::fs::read_dir(l.path("up", p)).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect()
    };
    assert_eq!(names_on_disk(""), [META_DIR, "Dir"]);
    assert_eq!(names_on_disk("Dir"), ["Sub"]);
    assert_eq!(names_on_disk("Dir\\Sub"), ["File.TXT"]);
    assert_eq!(l.read("up", "Dir\\Sub\\File.TXT"), "lower data");
    assert_eq!(l.read("up", "Dir\\Sub\\File.TXT:ads"), "stream");
    let up = hit(&u, "\\Dir\\Sub\\File.TXT").data;
    assert_eq!((up.mtime, up.size), (before.mtime, before.size), "the time of the last write is kept");
    // a write goes to the copy only
    {
        let s = n.st.read();
        s.file.as_ref().unwrap().seek_write(b"UPPER", 0).unwrap();
    }
    assert_eq!(l.read("up", "Dir\\Sub\\File.TXT"), "UPPER data");
    assert_eq!(l.read("lo1", "Dir\\Sub\\File.TXT"), "lower data");
    assert_eq!(win::get_attr(&lo_real).unwrap().mtime, before.mtime);
    // a second copy-up does nothing
    u.ensure_upper(&n, true).unwrap();
    u.ensure_writable(&n).unwrap();
    u.release_node(&n);
    assert_eq!(view(&u)["\\Dir\\Sub\\File.TXT"], entry(0, "UPPER data"));
}

/// A copy-up without data (the program opens the file to overwrite it) makes an empty upper
/// file; the attributes are copied.
/// @relation(REQ-COW-01, ISSUE-17)
#[test]
fn copy_up_without_data_makes_an_empty_upper_file() {
    let l = Lab::new();
    l.put("lo2", "t.txt", "will be overwritten");
    let real = l.path("lo2", "t.txt");
    set_ro(&real, true);
    let u = l.mount();
    let n = node(&u, "\\t.txt", false);
    u.ensure_upper(&n, false).unwrap();
    u.release_node(&n);
    assert_eq!(l.read("up", "t.txt"), "");
    assert!(std::fs::metadata(l.path("up", "t.txt")).unwrap().permissions().readonly(), "the read-only attribute is copied");
    assert_eq!(l.read("lo2", "t.txt"), "will be overwritten");
    set_ro(&real, false);
    set_ro(&l.path("up", "t.txt"), false);
}

/// A copy-up of a stream node copies the whole main file with all its streams.
/// @relation(REQ-COW-01)
#[test]
fn copy_up_of_a_stream_copies_the_main_file() {
    let l = Lab::new();
    l.put("lo1", "m.txt", "main");
    l.put("lo1", "m.txt:one", "1");
    l.put("lo1", "m.txt:two", "2");
    let u = l.mount();
    let h = hit(&u, "\\m.txt");
    let n = u.acquire_node(&w("\\m.txt:one"), &w(":one"), &h, true, false).unwrap();
    u.ensure_upper(&n, true).unwrap();
    assert!(n.st.read().writable);
    u.release_node(&n);
    assert_eq!(l.read("up", "m.txt"), "main");
    assert_eq!(l.read("up", "m.txt:one"), "1");
    assert_eq!(l.read("up", "m.txt:two"), "2");
}

/// `ensure_upper_path_locked` copies a file up and switches the node that is open on it.
/// @relation(REQ-COW-01, REQ-COW-06, ISSUE-17)
#[test]
fn copy_up_by_path_switches_the_open_node() {
    let l = Lab::new();
    l.put("lo1", "open.txt", "lower");
    l.put("up", "already.txt", "upper");
    let u = l.mount();
    let n = node(&u, "\\open.txt", true);
    {
        let g = u.lock_meta();
        u.ensure_upper_path_locked(&g, &w("\\open.txt")).unwrap();
        u.ensure_upper_path_locked(&g, &w("\\already.txt")).unwrap();
        assert_eq!(status(u.ensure_upper_path_locked(&g, &w("\\missing.txt"))), st::OBJECT_NAME_NOT_FOUND);
    }
    let s = n.st.read();
    assert_eq!(s.branch, 0, "the open node now uses the upper copy");
    let mut buf = [0u8; 5];
    s.file.as_ref().unwrap().seek_read(&mut buf, 0).unwrap();
    assert_eq!(&buf, b"lower");
    drop(s);
    u.release_node(&n);
    assert_eq!(l.read("up", "open.txt"), "lower");
}

/// An upper file that is read only can be opened, but not for writing.
/// @relation(REQ-COW-05)
#[test]
fn a_read_only_upper_file_is_not_writable() {
    let l = Lab::new();
    l.put("up", "ro.txt", "x");
    let real = l.path("up", "ro.txt");
    set_ro(&real, true);
    let u = l.mount();
    let n = node(&u, "\\ro.txt", true);
    assert!(!n.st.read().writable);
    assert_eq!(status(u.ensure_writable(&n)), st::ACCESS_DENIED);
    u.release_node(&n);
    set_ro(&real, false);
}

/// A folder node is copied up as a folder (no data); a node opened without a handle gets a
/// writable handle on its upper entry when it needs one; a second delete of a node is a no-op.
/// @relation(REQ-COW-01, REQ-BR-02, ISSUE-17)
#[test]
fn copy_up_of_a_folder_node_and_a_late_writable_handle() {
    let l = Lab::new();
    l.put("lo1", "Folder\\inside.txt", "L");
    l.put("up", "w.txt", "W");
    let u = l.mount();
    let d = node(&u, "\\FOLDER", false);
    u.ensure_upper(&d, true).unwrap();
    assert_eq!(d.st.read().branch, 0);
    u.release_node(&d);
    assert!(l.path("up", "Folder").is_dir(), "the folder is made in upper, in the case on disk");
    assert!(!l.exists("up", "Folder\\inside.txt"), "a folder copy-up copies no children");
    assert_eq!(hit(&u, "\\folder\\inside.txt").branch, 1);
    let n = node(&u, "\\w.txt", false);
    assert!(!n.st.read().writable && n.st.read().file.is_none());
    u.ensure_writable(&n).unwrap();
    assert!(n.st.read().writable);
    n.st.read().file.as_ref().unwrap().seek_write(b"X", 0).unwrap();
    u.delete_node(&n).unwrap();
    u.delete_node(&n).unwrap();
    u.release_node(&n);
    assert!(u.lookup(&w("\\w.txt")).is_none());
}

/// The copy-up temp folder is made again when it was removed while mounted.
/// @relation(REQ-COW-01)
#[test]
fn copy_up_makes_the_temp_folder_again() {
    let l = Lab::new();
    l.put("lo1", "c.txt", "data");
    let u = l.mount();
    std::fs::remove_dir_all(l.path("up", &format!("{META_DIR}\\{TMP_DIR}"))).unwrap();
    let n = node(&u, "\\c.txt", false);
    u.ensure_upper(&n, true).unwrap();
    u.release_node(&n);
    assert_eq!(l.read("up", "c.txt"), "data");
    assert!(l.exists("up", &format!("{META_DIR}\\{TMP_DIR}")));
}

/// A new entry needs a parent folder in the view; an upper file in the way of a parent is an
/// error, and nothing is created.
/// @relation(REQ-BR-02, ISSUE-17)
#[test]
fn a_new_entry_needs_a_parent_folder() {
    let l = Lab::new();
    l.put("up", "f", "a file");
    l.mkdir("lo1", "a\\b");
    let u = l.mount();
    assert_eq!(status(create(&u, "\\f\\x.txt", false, 0)), st::OBJECT_PATH_NOT_FOUND);
    assert_eq!(status(create(&u, "\\no\\such\\x.txt", false, 0)), st::OBJECT_PATH_NOT_FOUND);
    create(&u, "\\a\\b\\x.txt", false, 0).unwrap();
    assert!(l.exists("up", "a\\b\\x.txt"), "the lower parents are made in upper first");
    let g = u.lock_meta();
    assert_eq!(status(u.ensure_upper_dir(&g, &w("\\f"))), st::OBJECT_PATH_NOT_FOUND);
    assert_eq!(status(u.ensure_upper_dir(&g, &w("\\f\\deeper"))), st::OBJECT_PATH_NOT_FOUND);
    u.ensure_upper_dir(&g, &w("\\")).unwrap();
}

// ==================================================================== rename planning

/// A lower-only file is renamed in three steps: copy-up under the old name, the whiteout of the
/// old name, one move to the new name. The lower file stays.
/// @relation(REQ-COW-03, REQ-BR-01, ISSUE-17)
#[test]
fn rename_of_a_lower_file_copies_up_hides_and_moves() {
    let l = Lab::new();
    l.put("lo1", "Old.txt", "content");
    let u = l.mount();
    u.rename(&w("\\old.txt"), &w("\\New.txt"), false).unwrap();
    assert!(u.lookup(&w("\\old.txt")).is_none());
    assert_eq!(view(&u)["\\New.txt"], entry(0, "content"));
    assert!(l.marker("old.txt", HIDE_TAG));
    assert!(!l.exists("up", "Old.txt"), "the upper copy moved to the new name");
    assert_eq!(l.read("lo1", "Old.txt"), "content");
    assert_eq!(view(&l.mount()).len(), 1);
}

/// A rename that would break the view is refused, and nothing changes.
/// @relation(REQ-COW-03, ISSUE-17)
#[test]
fn rename_refuses_bad_targets() {
    let l = Lab::new();
    l.put("lo1", "a.txt", "A");
    l.put("lo2", "b.txt", "B");
    l.put("lo1", "d\\in.txt", "D");
    l.mkdir("up", "e");
    let u = l.mount();
    let before = view(&u);
    let r = |from: &str, to: &str, repl: bool| status(u.rename(&w(from), &w(to), repl));
    assert_eq!(r("\\a.txt", "\\b.txt", false), st::OBJECT_NAME_COLLISION);
    assert_eq!(r("\\a.txt", "\\e", true), st::ACCESS_DENIED, "a folder is never replaced");
    assert_eq!(r("\\a.txt", "\\nodir\\a.txt", false), st::OBJECT_PATH_NOT_FOUND);
    assert_eq!(r("\\a.txt", "\\b.txt\\a.txt", false), st::OBJECT_PATH_NOT_FOUND);
    assert_eq!(r("\\d", "\\d\\inner", false), st::INVALID_PARAMETER, "a folder cannot move into itself");
    assert_eq!(r("\\a.txt:s", "\\x.txt", false), st::INVALID_PARAMETER);
    assert_eq!(r("\\a.txt", "\\.unionfs\\x", false), st::ACCESS_DENIED);
    assert_eq!(r("\\missing.txt", "\\x.txt", false), st::OBJECT_NAME_NOT_FOUND);
    assert_eq!(view(&u), before);
    assert!(u.wo.read().hidden.is_empty(), "no whiteout was written");
}

/// A rename that replaces a file: the target goes, an open node of the target is retired, and an
/// open target is replaced like NTFS does for a POSIX rename.
/// @relation(REQ-COW-02, ISSUE-17)
#[test]
fn rename_replaces_an_open_target() {
    let l = Lab::new();
    l.put("lo1", "src.txt", "new");
    l.put("up", "dst.txt", "old");
    l.put("lo2", "dst.txt", "older");
    let u = l.mount();
    let target = node(&u, "\\dst.txt", true);
    u.rename(&w("\\src.txt"), &w("\\dst.txt"), true).unwrap();
    assert!(target.st.read().deleted, "the replaced node is retired");
    u.release_node(&target);
    let v = view(&u);
    assert_eq!(v.len(), 1);
    assert_eq!(v["\\dst.txt"], entry(0, "new"));
    assert!(l.marker("src.txt", HIDE_TAG));
    assert!(!l.marker("dst.txt", HIDE_TAG));
}

/// When the move to the new name fails, the whiteout of the old name is taken back: the view is
/// the old one (the file is in upper now, with the same content).
/// @relation(REQ-CRASH-01, ISSUE-17)
#[test]
fn a_failed_rename_takes_its_whiteout_back() {
    let l = Lab::new();
    l.put("lo1", "a.txt", "A");
    l.put("up", "b.txt", "B");
    let u = l.mount();
    let before = view(&u);
    let held = hold(&l.path("up", "b.txt"));
    assert_ne!(status(u.rename(&w("\\a.txt"), &w("\\b.txt"), true)), 0);
    drop(held);
    assert!(!l.marker("a.txt", HIDE_TAG));
    let after: BTreeMap<String, String> = view(&u).into_iter().map(|(k, (_, d))| (k, d)).collect();
    let before: BTreeMap<String, String> = before.into_iter().map(|(k, (_, d))| (k, d)).collect();
    assert_eq!(after, before);
}

/// A merged folder is renamed with all its content: the visible tree is copied up under the old
/// name, then moved; the old name gets a whiteout. Open nodes below it follow the new name.
/// @relation(REQ-COW-03, REQ-CRASH-01, REQ-MRG-03, ISSUE-17)
#[test]
fn rename_of_a_merged_folder_moves_the_whole_view_and_rekeys_open_nodes() {
    let l = Lab::new();
    l.put("up", "m\\u.txt", "U");
    l.put("lo1", "m\\l1.txt", "L1");
    l.put("lo2", "m\\deep\\l2.txt", "L2");
    l.put("lo2", "m\\hidden.txt", "H");
    let u = l.mount();
    del(&u, "\\m\\hidden.txt").unwrap();
    let open = node(&u, "\\m\\deep\\l2.txt", true);
    assert_eq!(open.st.read().branch, 2);
    u.rename(&w("\\m"), &w("\\n"), false).unwrap();
    let v = view(&u);
    let keys: Vec<&str> = v.keys().map(|k| k.as_str()).collect();
    assert_eq!(keys, ["\\n", "\\n\\deep", "\\n\\deep\\l2.txt", "\\n\\l1.txt", "\\n\\u.txt"]);
    assert!(v.values().all(|(b, _)| *b == 0), "everything is in upper now");
    assert!(l.marker("m", HIDE_TAG));
    assert!(!l.exists("up", &format!("{META_DIR}\\m")), "the markers below the old name are gone");
    {
        let s = open.st.read();
        assert_eq!(wstr::s(&s.key), "\\n\\deep\\l2.txt");
        assert_eq!(s.branch, 0);
        assert!(s.writable, "the handle was opened again on the upper copy");
    }
    u.release_node(&open);
    assert_eq!(view(&l.mount()), v);
}

/// A folder renamed to a name where a lower branch has a folder gets an opaque marker, so the
/// lower content of the new name does not mix in.
/// @relation(REQ-FMT-03, REQ-COW-03, ISSUE-17)
#[test]
fn rename_onto_a_lower_folder_name_makes_the_target_opaque() {
    let l = Lab::new();
    l.put("up", "src\\mine.txt", "M");
    l.put("lo1", "dst\\theirs.txt", "T");
    l.put("lo1", "x.txt", "X");
    let u = l.mount();
    // the lower folder dst is deleted first (else the rename is a collision)
    del(&u, "\\dst\\theirs.txt").unwrap();
    del(&u, "\\dst").unwrap();
    u.rename(&w("\\src"), &w("\\dst"), false).unwrap();
    assert!(l.marker("dst", OPAQUE_TAG));
    assert!(!l.marker("dst", HIDE_TAG));
    assert_eq!(names(&u, "\\dst"), ["mine.txt"]);
    assert_eq!(view(&l.mount()).len(), 3, "dst, dst\\mine.txt and x.txt");
}

/// Case-only renames: a file in one step, a merged folder with its opaque marker first.
/// @relation(REQ-COW-03, ISSUE-17)
#[test]
fn case_only_renames() {
    let l = Lab::new();
    l.put("up", "upfile.txt", "U");
    l.put("lo1", "lofile.txt", "L");
    l.put("up", "Merged\\u.txt", "U");
    l.put("lo1", "Merged\\l.txt", "L");
    l.put("up", "UpDir\\x.txt", "X");
    let u = l.mount();
    u.rename(&w("\\upfile.txt"), &w("\\UPFILE.txt"), false).unwrap();
    u.rename(&w("\\lofile.txt"), &w("\\LoFile.TXT"), false).unwrap();
    u.rename(&w("\\Merged"), &w("\\MERGED"), false).unwrap();
    u.rename(&w("\\UpDir"), &w("\\updir"), false).unwrap();
    let mut root = names(&u, "\\");
    root.sort();
    assert_eq!(root, ["LoFile.TXT", "MERGED", "UPFILE.txt", "updir"]);
    assert!(l.marker("MERGED", OPAQUE_TAG), "the merged folder is complete in upper and opaque");
    assert!(!l.marker("updir", OPAQUE_TAG) && !l.marker("UpDir", OPAQUE_TAG));
    let mut m = names(&u, "\\merged");
    m.sort();
    assert_eq!(m, ["l.txt", "u.txt"]);
    assert_eq!(hit(&u, "\\merged\\l.txt").branch, 0);
    assert_eq!(l.read("up", "LoFile.TXT"), "L");
    assert!(!l.marker("lofile.txt", HIDE_TAG), "a case-only rename writes no whiteout");
    assert_eq!(view(&l.mount()).len(), 7);
}

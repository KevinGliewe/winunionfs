//! Property test of the merged view (ISSUE-17 check, also for ISSUE-31): random small branch
//! layouts are made on disk from fixed seeds, and `lookup`, `lookup_with_sd` and `list_dir` are
//! compared with a small model of the unionfs-fuse rules:
//!
//! - a name is visible in the first branch that has it;
//! - a whiteout in the upper branch hides the lower entries of the name and everything below it;
//!   an opaque marker hides the lower entries below the folder;
//! - an entry of a higher branch hides the entries of the same name below it, also when the type
//!   differs: a file in a higher branch hides a folder of the same name in a lower branch, and
//!   everything in that folder;
//! - names match without regard to case.
//!
//! Each disagreement is sorted into a kind, and the test prints the counts and a few examples.
//! The test fails on any disagreement. Seeds and layouts are fixed, so a run is repeatable.
//! WINUNIONFS_PROP_SEEDS sets another number of layouts (default 2000).

use super::*;
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

const NB: usize = 3;
const BRANCH_DIRS: [&str; NB] = ["up", "lo1", "lo2"];
const NAMES: [&str; 5] = ["a", "A", "b", "B", "c"];
const WORKERS: u64 = 8;

/// splitmix64: a small, fixed random number generator (no crate needed).
struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Kind {
    File,
    Dir,
}

type P = Vec<String>; // upper-case components

fn key(p: &[String]) -> String {
    p.join("\\")
}

/// The layout of one case: per branch the entries (upper-case path -> kind and the name of the
/// last component as it is on disk), and the markers of the upper branch.
#[derive(Default)]
struct Layout {
    br: [BTreeMap<String, (Kind, String)>; NB],
    hide: BTreeSet<String>,
    opaque: BTreeSet<String>,
    /// The markers as written: (relative path in the case written, tag).
    markers: Vec<(String, &'static str)>,
}

impl Layout {
    fn random(seed: u64) -> Layout {
        let mut r = Rng(seed.wrapping_mul(0x5851_F42D_4C95_7F2D) ^ 0x1234_5678);
        let mut l = Layout::default();
        for b in 0..NB {
            let n = r.below(7);
            for _ in 0..n {
                let depth = 1 + r.below(3) as usize;
                let comps: Vec<&str> = (0..depth).map(|_| NAMES[r.below(NAMES.len() as u64) as usize]).collect();
                let kind = if r.below(2) == 0 { Kind::File } else { Kind::Dir };
                l.add(b, &comps, kind);
            }
        }
        let n = r.below(4);
        for _ in 0..n {
            let depth = 1 + r.below(3) as usize;
            let comps: Vec<&str> = (0..depth).map(|_| NAMES[r.below(NAMES.len() as u64) as usize]).collect();
            let rel = comps.join("\\");
            if r.below(5) < 3 {
                l.hide.insert(rel.to_uppercase());
                l.markers.push((rel, HIDE_TAG));
            } else {
                l.opaque.insert(rel.to_uppercase());
                l.markers.push((rel, OPAQUE_TAG));
            }
        }
        l
    }

    /// Adds an entry to branch `b` with its parent folders; nothing when a parent is a file
    /// there or the name exists already.
    fn add(&mut self, b: usize, comps: &[&str], kind: Kind) {
        for i in 1..=comps.len() {
            let k = comps[..i].join("\\").to_uppercase();
            let last = i == comps.len();
            match self.br[b].get(&k) {
                Some((Kind::File, _)) => return,
                Some((Kind::Dir, _)) => {
                    if last {
                        return;
                    }
                }
                None => {
                    let kd = if last { kind } else { Kind::Dir };
                    self.br[b].insert(k, (kd, comps[i - 1].to_string()));
                }
            }
        }
    }

    /// The path on disk of the entry `k` of branch `b` (each component in its case on disk).
    fn disk_path(&self, root: &Path, b: usize, k: &str) -> PathBuf {
        let comps: Vec<&str> = k.split('\\').collect();
        let mut p = root.join(BRANCH_DIRS[b]);
        for i in 1..=comps.len() {
            p.push(&self.br[b][&comps[..i].join("\\")].1);
        }
        p
    }

    fn make(&self, root: &Path) {
        for (b, d) in BRANCH_DIRS.iter().enumerate() {
            std::fs::create_dir_all(root.join(d)).unwrap();
            for (k, (kind, _)) in &self.br[b] {
                let p = self.disk_path(root, b, k);
                match kind {
                    Kind::Dir => std::fs::create_dir(&p).unwrap(),
                    Kind::File => std::fs::write(&p, BRANCH_DIRS[b]).unwrap(),
                }
            }
        }
        for (rel, tag) in &self.markers {
            let p = root.join("up").join(META_DIR).join(format!("{rel}{tag}"));
            std::fs::create_dir_all(p.parent().unwrap()).unwrap();
            std::fs::write(&p, "").unwrap();
        }
    }

    fn describe(&self) -> String {
        let mut s = String::new();
        for (b, d) in BRANCH_DIRS.iter().enumerate() {
            let v: Vec<String> = self.br[b]
                .iter()
                .map(|(k, (kind, _))| {
                    let dk = self.disk_name(b, k);
                    if *kind == Kind::Dir { format!("{dk}\\") } else { dk }
                })
                .collect();
            s.push_str(&format!("{d}: [{}]  ", v.join(", ")));
        }
        let m: Vec<String> = self.markers.iter().map(|(r, t)| format!("{r}{t}")).collect();
        s.push_str(&format!("markers: [{}]", m.join(", ")));
        s
    }
    fn disk_name(&self, b: usize, k: &str) -> String {
        let comps: Vec<&str> = k.split('\\').collect();
        (1..=comps.len()).map(|i| self.br[b][&comps[..i].join("\\")].1.clone()).collect::<Vec<_>>().join("\\")
    }

    // ---------------------------------------------------------------- the model
    fn entry(&self, b: usize, p: &[String]) -> Option<Kind> {
        self.br[b].get(&key(p)).map(|e| e.0)
    }
    /// The lower branches cannot show `p`: a whiteout of `p` or of a folder above it, or an
    /// opaque marker of a folder above it.
    fn hidden(&self, p: &[String]) -> bool {
        (1..=p.len()).any(|i| self.hide.contains(&key(&p[..i])) || (i < p.len() && self.opaque.contains(&key(&p[..i]))))
    }
    /// The branches whose folder `q` takes part in the merged folder `q`, in priority order.
    fn parts(&self, q: &[String]) -> Vec<usize> {
        if q.is_empty() {
            return (0..NB).collect();
        }
        let mut v = Vec::new();
        for b in self.parts(&q[..q.len() - 1]) {
            if b > 0 && (self.hidden(q) || self.opaque.contains(&key(q))) {
                break;
            }
            match self.entry(b, q) {
                Some(Kind::Dir) => v.push(b),
                Some(Kind::File) => break,
                None => {}
            }
        }
        v
    }
    fn winner(&self, p: &[String]) -> Option<(usize, Kind)> {
        if p.is_empty() {
            return Some((0, Kind::Dir));
        }
        for i in 1..p.len() {
            if !matches!(self.winner(&p[..i]), Some((_, Kind::Dir))) {
                return None;
            }
        }
        for b in self.parts(&p[..p.len() - 1]) {
            if b > 0 && self.hidden(p) {
                return None;
            }
            if let Some(k) = self.entry(b, p) {
                return Some((b, k));
            }
        }
        None
    }
    /// The model listing of a visible folder: upper-case name -> (branch, kind, name on disk).
    fn list(&self, q: &[String]) -> BTreeMap<String, (usize, Kind, String)> {
        let mut out = BTreeMap::new();
        for b in self.parts(q) {
            for (k, (kind, disk)) in &self.br[b] {
                let c: P = k.split('\\').map(str::to_string).collect();
                if c.len() != q.len() + 1 || c[..q.len()] != *q {
                    continue;
                }
                let name = c[q.len()].clone();
                if out.contains_key(&name) || (b > 0 && self.hide.contains(k)) {
                    continue;
                }
                out.insert(name, (b, *kind, disk.clone()));
            }
        }
        out
    }
    /// A proper prefix of `p` (or `p` itself when `with_self`) is a file in a branch before `b`.
    fn file_above(&self, p: &[String], b: usize, with_self: bool) -> Option<usize> {
        let end = if with_self { p.len() } else { p.len().saturating_sub(1) };
        (1..=end).find(|&i| (0..b).any(|c| self.entry(c, &p[..i]) == Some(Kind::File)))
    }
}

fn upath(p: &[String]) -> W {
    w(&format!("\\{}", p.join("\\").to_lowercase()))
}

#[derive(Default)]
struct Tally {
    counts: BTreeMap<&'static str, usize>,
    /// The number of layouts with at least one disagreement of the kind.
    in_layouts: BTreeMap<&'static str, usize>,
    seen_now: BTreeSet<&'static str>,
    examples: BTreeMap<&'static str, Vec<String>>,
    layouts: usize,
    lookups: usize,
    listings: usize,
}
impl Tally {
    fn add(&mut self, kind: &'static str, seed: u64, l: &Layout, what: String) {
        *self.counts.entry(kind).or_default() += 1;
        if self.seen_now.insert(kind) {
            *self.in_layouts.entry(kind).or_default() += 1;
        }
        let ex = self.examples.entry(kind).or_default();
        if ex.len() < 3 {
            ex.push(format!("seed {seed}: {what}\n      layout: {}", l.describe()));
        }
    }
    fn merge(&mut self, o: Tally) {
        for (k, n) in o.counts {
            *self.counts.entry(k).or_default() += n;
        }
        for (k, n) in o.in_layouts {
            *self.in_layouts.entry(k).or_default() += n;
        }
        for (k, v) in o.examples {
            let ex = self.examples.entry(k).or_default();
            for e in v {
                if ex.len() < 3 {
                    ex.push(e);
                }
            }
        }
        self.layouts += o.layouts;
        self.lookups += o.lookups;
        self.listings += o.listings;
    }
}

const K1: &str = "K1 lookup below a name whose winner is a file (ISSUE-31, first example)";
const K2P: &str = "K2 lookup in a branch cut off by a file of a higher branch at the parent (ISSUE-31, second example)";
const K2D: &str = "K2 lookup in a branch cut off by a file of a higher branch at a folder further up";
const K3: &str = "K3 listing shows a child of a branch cut off by a file of a higher branch further up";
const OTHER_LOOKUP: &str = "OTHER lookup";
const OTHER_LIST: &str = "OTHER listing";
const OTHER_SD: &str = "OTHER lookup_with_sd differs from lookup";

fn check_layout(seed: u64, root: &Path, t: &mut Tally) {
    let l = Layout::random(seed);
    l.make(root);
    let br = |d: &str, rw| Branch { root: crate::cli::full_branch_path(root.join(d).to_str().unwrap()).unwrap(), rw };
    let u = Union::new(vec![br("up", true), br("lo1", false), br("lo2", false)], 60_000, false);
    u.load_whiteouts();
    t.layouts += 1;
    t.seen_now.clear();

    // the paths to look up: every entry of every branch, a missing child of each, the markers
    let mut paths: BTreeSet<P> = BTreeSet::new();
    for tree in &l.br {
        for k in tree.keys() {
            let p: P = k.split('\\').map(str::to_string).collect();
            let mut q = p.clone();
            q.push("ZZ".into());
            paths.insert(p);
            paths.insert(q);
        }
    }
    for k in l.hide.iter().chain(l.opaque.iter()) {
        paths.insert(k.split('\\').map(str::to_string).collect());
    }
    let mut sd = vec![0u8; 8192];
    for p in &paths {
        t.lookups += 1;
        let got = u.lookup(&upath(p)).map(|h| (h.branch, if h.is_dir() { Kind::Dir } else { Kind::File }));
        let want = l.winner(p);
        let got_sd = u.lookup_with_sd(&upath(p), &mut sd).map(|(h, _)| (h.branch, if h.is_dir() { Kind::Dir } else { Kind::File }));
        if got_sd != got {
            t.add(OTHER_SD, seed, &l, format!("\\{}: lookup {got:?}, lookup_with_sd {got_sd:?}", key(p)));
        }
        if got == want {
            continue;
        }
        let what = format!("lookup \\{}: union {got:?}, model {want:?}", key(p));
        let kind = match got {
            Some((b, _)) if (1..p.len()).any(|i| matches!(l.winner(&p[..i]), Some((_, Kind::File)))) => {
                let _ = b;
                K1
            }
            Some((b, _)) => match l.file_above(p, b, false) {
                Some(i) if i == p.len() - 1 => K2P,
                Some(_) => K2D,
                None => OTHER_LOOKUP,
            },
            None => OTHER_LOOKUP,
        };
        t.add(kind, seed, &l, what);
    }

    // the listings of every folder that the model shows
    let mut dirs: BTreeSet<P> = BTreeSet::new();
    dirs.insert(Vec::new());
    for p in &paths {
        if matches!(l.winner(p), Some((_, Kind::Dir))) {
            dirs.insert(p.clone());
        }
    }
    for q in &dirs {
        t.listings += 1;
        let want = l.list(q);
        let mut got: BTreeMap<String, (usize, Kind, String)> = BTreeMap::new();
        let mut twice = false;
        u.list_dir(&upath(q), &w("*"), |e, b| {
            let name = wstr::s(e.name);
            let kind = if e.data.is_dir() { Kind::Dir } else { Kind::File };
            twice |= got.insert(name.to_uppercase(), (b, kind, name)).is_some();
            true
        });
        if twice {
            t.add(OTHER_LIST, seed, &l, format!("listing \\{}: a name is listed twice", key(q)));
        }
        if got == want {
            continue;
        }
        let extra: Vec<&String> = got.keys().filter(|k| !want.contains_key(*k)).collect();
        let only_extra = want.iter().all(|(k, v)| got.get(k) == Some(v));
        let all_k3 = only_extra
            && extra.iter().all(|k| {
                let b = got[*k].0;
                l.file_above(q, b, true).is_some()
            });
        let what =
            format!("listing \\{}: union {:?}, model {:?}", key(q), got.values().collect::<Vec<_>>(), want.values().collect::<Vec<_>>());
        t.add(if all_k3 { K3 } else { OTHER_LIST }, seed, &l, what);
    }
}

struct Root(PathBuf);
impl Drop for Root {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// 2000 random layouts of three branches (files, folders, whiteouts, opaque markers, names that
/// differ in case): `lookup`, `lookup_with_sd` and `list_dir` agree with the model.
/// @relation(REQ-MRG-02, REQ-MRG-03, REQ-MRG-04, REQ-DEL-01, REQ-FMT-03, ISSUE-31)
#[test]
fn random_layouts_match_the_model_of_the_merged_view() {
    let n: u64 = std::env::var("WINUNIONFS_PROP_SEEDS").ok().and_then(|s| s.parse().ok()).unwrap_or(2000);
    let start = Instant::now();
    let total = std::thread::scope(|sc| {
        let hs: Vec<_> = (0..WORKERS)
            .map(|wk| {
                sc.spawn(move || {
                    let root = Root(std::env::temp_dir().join(format!("winunionfs-prop-{}-{wk}", std::process::id())));
                    let _ = std::fs::remove_dir_all(&root.0);
                    let mut t = Tally::default();
                    let mut seed = wk;
                    while seed < n {
                        let dir = root.0.join(seed.to_string());
                        check_layout(seed, &dir, &mut t);
                        std::fs::remove_dir_all(&dir).unwrap();
                        seed += WORKERS;
                    }
                    t
                })
            })
            .collect();
        let mut all = Tally::default();
        for h in hs {
            all.merge(h.join().unwrap());
        }
        all
    });
    let mut report = format!(
        "property test: {} layouts, {} lookups, {} listings in {:.1} s\n",
        total.layouts,
        total.lookups,
        total.listings,
        start.elapsed().as_secs_f64()
    );
    for (k, c) in &total.counts {
        report.push_str(&format!("  {c:5} times in {:4} layouts  {k}\n", total.in_layouts[k]));
        for e in &total.examples[k] {
            report.push_str(&format!("    {e}\n"));
        }
    }
    println!("{report}");
    assert_eq!(total.layouts as u64, n);
    assert!(total.counts.is_empty(), "the merged view differs from the model:\n{report}");
}

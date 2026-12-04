//! The union core: branches, whiteouts, lookup, caches, nodes, copy-up, delete, rename.
//! A port of the `Union` class of winunionfs.cpp with the same semantics and on-disk format.

use crate::wstr::{HashMap, HashSet};
use std::fs::File;
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Instant;

use parking_lot::{Mutex, MutexGuard, RwLock};
use winfsp::FspError;
use winfsp::filesystem::FileInfo;

use crate::crash;
use crate::journal::{self, Ident, Journal};
use crate::win::{self, AttrData, W};
use crate::wstr::{self, BS, concat, iequals, rel, upper, w};
use crate::{log, vlog};

/// The folder at the root of the upper branch that holds all marker files.
/// @relation(REQ-FMT-01, REQ-FMT-04)
pub const META_DIR: &str = ".unionfs";
/// Name suffix of a whiteout marker (`.unionfs\REL_HIDDEN~`).
/// @relation(REQ-FMT-02, REQ-FMT-04)
pub const HIDE_TAG: &str = "_HIDDEN~";
/// Name suffix of an opaque marker (`.unionfs\REL_OPAQUE~`).
/// @relation(REQ-FMT-03, REQ-FMT-04)
pub const OPAQUE_TAG: &str = "_OPAQUE~";
pub const TMP_DIR: &str = ".copyup_TMP~";
pub const ALLOCATION_UNIT: u64 = 4096;

pub type R<T> = Result<T, FspError>;

/// NTSTATUS values used by the union.
pub mod st {
    pub const OBJECT_NAME_INVALID: u32 = 0xC000_0033;
    pub const OBJECT_NAME_NOT_FOUND: u32 = 0xC000_0034;
    pub const OBJECT_NAME_COLLISION: u32 = 0xC000_0035;
    pub const OBJECT_PATH_NOT_FOUND: u32 = 0xC000_003A;
    pub const ACCESS_DENIED: u32 = 0xC000_0022;
    pub const INVALID_PARAMETER: u32 = 0xC000_000D;
    pub const INVALID_DEVICE_REQUEST: u32 = 0xC000_0010;
    pub const END_OF_FILE: u32 = 0xC000_0011;
    pub const MEDIA_WRITE_PROTECTED: u32 = 0xC000_00A2;
    pub const FILE_IS_A_DIRECTORY: u32 = 0xC000_00BA;
    pub const DIRECTORY_NOT_EMPTY: u32 = 0xC000_0101;
    pub const NOT_A_DIRECTORY: u32 = 0xC000_0103;
    pub const CANNOT_DELETE: u32 = 0xC000_0121;
    pub const FILE_DELETED: u32 = 0xC000_0123;
}
pub fn nt(code: u32) -> FspError {
    FspError::NTSTATUS(code as i32)
}
pub fn w32(code: u32) -> FspError {
    FspError::WIN32(code)
}
pub fn io(e: std::io::Error) -> FspError {
    FspError::from(e)
}
const ERROR_FILE_NOT_FOUND: u32 = 2;
const ERROR_PATH_NOT_FOUND: u32 = 3;
const ERROR_ACCESS_DENIED: u32 = 5;
const ERROR_SHARING_VIOLATION: u32 = 32;
const ERROR_INSUFFICIENT_BUFFER: u32 = 122;
const ERROR_INVALID_NAME: u32 = 123;
const ERROR_ALREADY_EXISTS: u32 = 183;
const ERROR_DIRECTORY: u32 = 267;

pub fn clean_attrs(a: u32) -> u32 {
    let a = a & !win::FILE_ATTRIBUTE_REPARSE_POINT; // reparse points in branches are followed
    if a == 0 { win::FILE_ATTRIBUTE_NORMAL } else { a }
}
pub fn info_from_data(d: &AttrData, index: u64) -> FileInfo {
    let size = if d.is_dir() { 0 } else { d.size };
    FileInfo {
        file_attributes: clean_attrs(d.attrs),
        reparse_tag: 0,
        allocation_size: size.div_ceil(ALLOCATION_UNIT) * ALLOCATION_UNIT,
        file_size: size,
        creation_time: d.ctime,
        last_access_time: d.atime,
        last_write_time: d.mtime,
        change_time: d.mtime,
        index_number: index,
        hard_links: 0,
        ea_size: 0,
    }
}
fn info_from_handle(f: &File, index: u64) -> R<FileInfo> {
    let d = win::info_by_handle(f).map_err(io)?;
    // a handle never reports a directory size; the same formula as for data
    let mut fi = info_from_data(&d, index);
    fi.file_size = d.size;
    fi.allocation_size = d.size.div_ceil(ALLOCATION_UNIT) * ALLOCATION_UNIT;
    Ok(fi)
}

pub struct Branch {
    pub root: W, // "\\?\C:\x\y" without trailing backslash
    pub rw: bool,
}

#[derive(Clone, Default)]
pub struct Hit {
    pub branch: usize,
    pub real: W,
    pub data: AttrData,
}
impl Hit {
    pub fn is_dir(&self) -> bool {
        self.data.is_dir()
    }
}

/// The mutable part of a node. Every field can change through copy-up, rename or delete, so it
/// is only reachable through the node's lock: reading `key` without the lock does not compile
/// (verifier finding (a) of the C++ version, where Rename changed `key` while other operations
/// read it unlocked).
/// @relation(REQ-APP-07)
pub struct NodeState {
    pub key: W,  // union path incl. stream suffix, case as first opened
    pub ukey: W, // upper-case key (map key)
    pub branch: usize,
    pub real: W, // real path in that branch (incl. stream suffix)
    pub file: Option<File>,
    pub writable: bool,
    pub deleted: bool,
    /// The file ID of the upper entry when it is known (from the lookup handle); 0 = unknown.
    pub file_id: u64,
    /// SetDelete(true) was called and no SetDelete(false) took it back (the delete disposition
    /// of WinFsp's file node, which is per file, not per handle). A FILE_DELETE_ON_CLOSE handle
    /// never sets it.
    pub del_disp: bool,
    /// The number of the open delete intent in the journal; 0 = none.
    pub intent: u64,
}
impl NodeState {
    /// A node state with the given identity and no delete request.
    pub fn new(key: W, branch: usize, real: W, file: Option<File>, writable: bool) -> NodeState {
        NodeState { ukey: upper(&key), key, branch, real, file, writable, deleted: false, file_id: 0, del_disp: false, intent: 0 }
    }
}

/// All opens of one union path share one node (and one lazily opened backing handle).
pub struct Node {
    pub is_dir: bool,
    pub stream: W,  // stream suffix or empty; never changes
    pub index: u64, // index number; never changes
    pub st: RwLock<NodeState>,
}
impl Node {
    pub fn key(&self) -> W {
        self.st.read().key.clone()
    }
}

/// An entry of the node table: the node and the number of open descriptors that use it.
struct NodeEntry {
    node: Arc<Node>,
    refs: usize,
}

/// Proof that the structural lock is held (create/delete/rename/copy-up). Functions that need
/// it take `&MetaGuard`, so they cannot be called without the lock, and the lock is never taken
/// twice on one thread (the C++ version used a recursive CRITICAL_SECTION for that).
/// @relation(REQ-APP-07)
pub struct MetaGuard<'a>(#[allow(dead_code)] MutexGuard<'a, ()>);

struct DirCacheEntry {
    stamp: Instant,
    cgen: u32,
    names: HashMap<W, (usize, AttrData)>,
}
struct SdCacheEntry {
    stamp: Instant,
    cgen: u32,
    sd: Vec<u8>,
}
/// What one branch has at a union path (see `file_on_path`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PathState {
    Dir,
    File,
    Missing,
}
struct PathCacheEntry {
    stamp: Instant,
    cgen: u32,
    state: PathState,
}
#[derive(Default)]
struct Caches {
    dir: HashMap<W, DirCacheEntry>, // by upper-case dir union path
    sd: HashMap<W, SdCacheEntry>,   // by upper-case real path
    /// The results of `file_on_path`, by branch number (first u16) + upper-case union path.
    path: HashMap<W, PathCacheEntry>,
}
#[derive(Default)]
struct Whiteouts {
    hidden: HashSet<W>, // upper-case rel paths
    opaque: HashSet<W>,
}

/// The result of reading a security descriptor into the caller's buffer.
pub enum SdOut {
    Len(usize),
    TooSmall(usize),
    Err(FspError),
}

pub struct Union {
    pub br: Vec<Branch>,
    pub has_rw: bool,
    pub meta_root: W,
    meta: Mutex<()>,
    wo: RwLock<Whiteouts>,
    nodes: Mutex<HashMap<W, NodeEntry>>,
    tmp_counter: AtomicU32,
    pub cache_ms: u64,
    pub cache_on: bool,
    cache_gen: AtomicU32,
    cache: RwLock<Caches>,
    pub hub: crate::watch::NotifyHub,
    /// The delete-intent journal; made at the first delete request (see `journal`).
    journal: Mutex<Option<Journal>>,
    /// True after the mount-time repair: from then on, delete intents are recorded.
    journal_allowed: std::sync::atomic::AtomicBool,
}

/// What the mount-time repair did with one open delete intent.
#[derive(Debug, PartialEq, Eq)]
pub enum Repair {
    /// The entry was unchanged and is deleted now.
    Finished,
    /// The name is not visible any more: nothing to do.
    Gone,
    /// The entry changed since the intent was recorded (another file ID, or an upper entry
    /// where there was none): the intent is dropped.
    Changed,
    /// A folder that is not empty in the merged view: the intent is dropped.
    NotEmpty,
    /// The delete failed (the error is logged).
    Failed,
}

impl Union {
    /// The union has a writable branch only when the first branch is the `--rw` branch.
    /// @relation(REQ-CLI-01)
    pub fn new(br: Vec<Branch>, cache_ms: u64, cache_on: bool) -> Union {
        let has_rw = br.first().is_some_and(|b| b.rw);
        let meta_root = if has_rw { concat(&[&br[0].root, &[BS], &w(META_DIR)]) } else { W::new() };
        Union {
            br,
            has_rw,
            meta_root,
            meta: Mutex::new(()),
            wo: RwLock::new(Whiteouts::default()),
            nodes: Mutex::new(HashMap::default()),
            tmp_counter: AtomicU32::new(0),
            cache_ms,
            cache_on,
            cache_gen: AtomicU32::new(1),
            cache: RwLock::new(Caches::default()),
            hub: crate::watch::NotifyHub::default(),
            journal: Mutex::new(None),
            journal_allowed: std::sync::atomic::AtomicBool::new(false),
        }
    }

    pub fn lock_meta(&self) -> MetaGuard<'_> {
        MetaGuard(self.meta.lock())
    }

    pub fn real_of(&self, b: usize, upath: &[u16]) -> W {
        if wstr::is_root(upath) { concat(&[&self.br[b].root, &[BS]]) } else { concat(&[&self.br[b].root, upath]) }
    }
    /// The marker file of `rel`: `.unionfs\` in the upper branch, then the relative path, then the tag.
    /// @relation(REQ-FMT-01, REQ-FMT-02, REQ-FMT-03)
    fn meta_path(&self, rel: &[u16], tag: &str) -> W {
        concat(&[&self.meta_root, &[BS], rel, &w(tag)])
    }

    // ---------------------------------------------------------------- caches
    /// Makes every cached lookup and listing stale (after each change through the union or in a branch).
    /// @relation(REQ-MRG-06)
    pub fn invalidate_cache(&self) {
        self.cache_gen.fetch_add(1, Ordering::AcqRel);
    }
    pub fn cache_gen(&self) -> u32 {
        self.cache_gen.load(Ordering::Acquire)
    }
    fn fresh(&self, stamp: Instant, cgen: u32) -> bool {
        cgen == self.cache_gen() && (stamp.elapsed().as_millis() as u64) <= self.cache_ms
    }
    /// The security descriptor cache is bounded: it is emptied when it holds more than 8192 entries.
    /// @relation(REQ-MEM-01)
    fn sd_store(&self, real: &[u16], sd: &[u8], cgen: u32) {
        if !self.cache_on {
            return;
        }
        let mut c = self.cache.write();
        if c.sd.len() > 8192 {
            c.sd.clear();
        }
        c.sd.insert(upper(real), SdCacheEntry { stamp: Instant::now(), cgen, sd: sd.to_vec() });
    }
    fn sd_query(&self, real: &[u16], buf: &mut [u8]) -> Option<SdOut> {
        if !self.cache_on {
            return None;
        }
        let c = self.cache.read();
        let e = c.sd.get(&upper(real))?;
        if !self.fresh(e.stamp, e.cgen) {
            return None;
        }
        if buf.len() < e.sd.len() {
            return Some(SdOut::TooSmall(e.sd.len()));
        }
        buf[..e.sd.len()].copy_from_slice(&e.sd);
        Some(SdOut::Len(e.sd.len()))
    }
    /// The listing cache is bounded: it is emptied when it holds more than 512 folders.
    /// @relation(REQ-MEM-01, REQ-PERF-01)
    pub fn cache_store(&self, udir: W, names: HashMap<W, (usize, AttrData)>, cgen: u32) {
        if !self.cache_on {
            return;
        }
        let mut c = self.cache.write();
        if c.dir.len() > 512 {
            c.dir.clear();
        }
        c.dir.insert(udir, DirCacheEntry { stamp: Instant::now(), cgen, names });
    }
    /// The cache of `file_on_path` is bounded: it is emptied when it holds more than 8192 entries.
    /// @relation(REQ-MEM-01, REQ-PERF-01)
    fn path_store(&self, key: &[u16], state: PathState, cgen: u32) {
        if !self.cache_on {
            return;
        }
        let mut c = self.cache.write();
        if c.path.len() > 8192 {
            c.path.clear();
        }
        c.path.insert(key.to_vec(), PathCacheEntry { stamp: Instant::now(), cgen, state });
    }
    fn path_query(&self, key: &[u16]) -> Option<PathState> {
        if !self.cache_on {
            return None;
        }
        let c = self.cache.read();
        let e = c.path.get(key)?;
        if !self.fresh(e.stamp, e.cgen) {
            return None;
        }
        Some(e.state)
    }
    /// Some(Some((branch, data))) = cached, Some(None) = known absent, None = unknown
    /// @relation(REQ-MRG-06, REQ-PERF-01)
    fn cache_query(&self, upath: &[u16]) -> Option<Option<(usize, AttrData)>> {
        if !self.cache_on || wstr::is_root(upath) {
            return None;
        }
        let i = upath.iter().rposition(|&c| c == BS)?;
        let udir = if i == 0 { vec![BS] } else { upper(&upath[..i]) };
        let uname = upper(&upath[i + 1..]);
        let c = self.cache.read();
        let e = c.dir.get(&udir)?;
        if !self.fresh(e.stamp, e.cgen) {
            return None;
        }
        Some(e.names.get(&uname).copied())
    }

    // ---------------------------------------------------------------- whiteouts
    fn tmp_dir(&self) -> W {
        concat(&[&self.meta_root, &[BS], &w(TMP_DIR)])
    }
    fn journal_path(&self) -> W {
        concat(&[&self.tmp_dir(), &[BS], &w(journal::JOURNAL_FILE)])
    }

    /// Mount time: reads all markers of the upper branch, so deletes survive a new mount, and
    /// repairs what a killed process left behind. The steps, in this order:
    ///
    /// 1. Load the whiteout and opaque markers.
    /// 2. Finish the delete intents that are still open in the journal (`repair_intents`).
    ///    Each finished delete is complete on disk before the next step, so a kill during the
    ///    repair leaves the journal in place and the next mount repeats the repair.
    /// 3. Remove the copy-up temp folder (half-written copies and the old journal) and make it
    ///    again, empty.
    /// 4. Allow the journal: a new, empty journal file is made at the first delete request, so
    ///    a mount that deletes nothing adds no file to the upper branch.
    ///
    /// @relation(REQ-DEL-04, REQ-FMT-01, REQ-FMT-04, REQ-CRASH-06)
    pub fn load_whiteouts(&self) {
        let _ = win::create_directory(&self.meta_root, None);
        let _ = win::set_file_attributes(&self.meta_root, win::FILE_ATTRIBUTE_HIDDEN | win::FILE_ATTRIBUTE_SYSTEM);
        let (mut nh, mut no) = (0usize, 0usize);
        let mut wo = self.wo.write();
        load_dir(&self.meta_root, &[], &mut wo, &mut nh, &mut no);
        drop(wo);
        log!("loaded {} whiteouts, {} opaque markers from {}", nh, no, wstr::s(&self.meta_root));
        self.repair_intents();
        delete_tree(&self.tmp_dir());
        let _ = win::create_directory(&self.tmp_dir(), None);
        self.journal_allowed.store(true, Ordering::Release);
    }

    /// The open journal, made at the first use. None before the mount-time repair, without an
    /// upper branch, or when the file cannot be made (logged).
    fn journal(&self) -> Option<parking_lot::MappedMutexGuard<'_, Journal>> {
        if !self.journal_allowed.load(Ordering::Acquire) {
            return None;
        }
        let mut g = self.journal.lock();
        if g.is_none() {
            let p = self.journal_path();
            let made = Journal::create(&p).or_else(|e| {
                if e.raw_os_error() != Some(ERROR_PATH_NOT_FOUND as i32) {
                    return Err(e);
                }
                let _ = win::create_directory(&self.tmp_dir(), None);
                Journal::create(&p)
            });
            match made {
                Ok(j) => *g = Some(j),
                Err(e) => {
                    log!(
                        "cannot create the delete-intent journal {}: {} (a delete under way when the process is killed can be lost)",
                        wstr::s(&p),
                        e
                    );
                    return None;
                }
            }
        }
        parking_lot::MutexGuard::try_map(g, |o| o.as_mut()).ok()
    }

    /// Finishes every delete intent that is still open in the journal of the last run.
    /// @relation(REQ-CRASH-06)
    fn repair_intents(&self) {
        let open = journal::read_open(&self.journal_path());
        if open.is_empty() {
            return;
        }
        let g = self.lock_meta();
        for it in &open {
            let r = self.finish_intent(&g, it);
            log!("repair: delete intent {} for {}: {:?}", it.seq, wstr::s(&it.path), r);
        }
        self.invalidate_cache();
    }

    /// Finishes one delete intent, but only when the entry is still the one that the intent
    /// names: the same upper file ID, or (for a lower-only entry) still no upper entry. This
    /// check makes the repair safe when the branches were changed between the crash and this
    /// mount, and it makes the repair idempotent: a delete that is complete on disk is `Gone`
    /// or `Changed` the second time.
    ///
    /// An intent can name more than one identity (`A` lines, written before a copy-up or a
    /// rename moved the entry, ISSUE-23). Each one is checked in the same strict way; the delete
    /// is finished only when exactly one of them is the entry on disk. Two at once cannot come
    /// from the union's own steps (an upper file ID is at one name only, and a lower-only
    /// identity needs a name without an upper entry); only a change by hand can make them, and
    /// then nothing is deleted.
    /// @relation(REQ-CRASH-06, ISSUE-23)
    pub fn finish_intent(&self, g: &MetaGuard, it: &journal::Intent) -> Repair {
        let mut found: Option<(&[u16], Hit)> = None;
        let mut seen: Vec<(Ident, W)> = Vec::new();
        let mut result = Repair::Gone;
        for (ident, key) in it.candidates() {
            if seen.iter().any(|(i, k)| *i == ident && iequals(k, key)) {
                continue; // the same identity again (another case of the same name)
            }
            seen.push((ident, key.to_vec()));
            match self.intent_entry(ident, key) {
                Ok(hit) => {
                    if found.is_some() {
                        log!("repair: delete intent {} names more than one entry; nothing is deleted", it.seq);
                        return Repair::Changed;
                    }
                    found = Some((key, hit));
                }
                Err(Repair::Gone) => {}
                Err(r) => result = r,
            }
        }
        let Some((key, hit)) = found else { return result };
        if key != it.path.as_slice() {
            log!("repair: delete intent {}: the entry is {} now", it.seq, wstr::s(key));
        }
        if hit.is_dir() && self.dir_has_visible_children(key) {
            return Repair::NotEmpty;
        }
        match self.remove_entry(g, key, hit.is_dir(), None) {
            Ok(()) => Repair::Finished,
            Err(e) => {
                // Debug output, not to_ntstatus: that call loads the WinFsp DLL, and a unit test
                // that reaches this path must not need it
                log!("repair: delete of {} failed: {:?}", wstr::s(key), e);
                Repair::Failed
            }
        }
    }

    /// The visible entry `key` when it has the identity `ident`; else `Gone` (the name is not
    /// visible) or `Changed` (it is another entry, or a name the repair must never touch).
    fn intent_entry(&self, ident: Ident, key: &[u16]) -> Result<Hit, Repair> {
        if wstr::is_root(key) || wstr::is_meta_rel(rel(key)) || key.contains(&wstr::COLON) {
            return Err(Repair::Changed);
        }
        let hit = self.lookup(key).ok_or(Repair::Gone)?;
        let ureal = self.real_of(0, key);
        let upper_now = win::get_attr(&ureal);
        let same = match ident {
            Ident::Upper(id) => upper_now.is_some() && win::file_index(&ureal) == Some(id),
            Ident::Lower => upper_now.is_none() && hit.branch != 0,
        };
        if same { Ok(hit) } else { Err(Repair::Changed) }
    }

    // ---------------------------------------------------------------- delete intents
    /// The identity of the entry that a delete of this node removes.
    fn ident_of(&self, s: &NodeState) -> Option<Ident> {
        if s.branch != 0 {
            return Some(Ident::Lower);
        }
        if let Some(f) = &s.file {
            if let Ok(d) = win::info_by_handle(f) {
                return Some(Ident::Upper(d.index));
            }
        }
        if s.file_id != 0 {
            return Some(Ident::Upper(s.file_id));
        }
        win::file_index(&s.real).map(Ident::Upper)
    }

    /// Brings the journal in line with the delete request of a node: an intent is open while
    /// the node is not deleted and has a pending delete. The caller holds the node's write lock.
    /// The record is on disk when this returns.
    /// @relation(REQ-CRASH-04)
    fn sync_intent(&self, s: &mut NodeState, is_stream: bool) {
        let want = !s.deleted && !is_stream && s.del_disp;
        if want && s.intent == 0 {
            if !self.journal_allowed.load(Ordering::Acquire) {
                return;
            }
            let Some(ident) = self.ident_of(s) else {
                log!("delete intent not recorded, no file ID for {}", wstr::s(&s.key));
                return;
            };
            let Some(mut j) = self.journal() else { return };
            match j.intent(None, ident, &s.key) {
                Ok(seq) => s.intent = seq,
                Err(e) => log!("journal write failed for {}: {}", wstr::s(&s.key), e),
            }
        } else if !want && s.intent != 0 {
            let Some(mut j) = self.journal() else { return };
            if let Err(e) = j.done(s.intent) {
                log!("journal write failed for {}: {}", wstr::s(&s.key), e);
            }
            s.intent = 0;
        }
    }

    /// Writes the intent of a node again after its path or identity changed (copy-up, rename).
    fn relog_intent(&self, s: &NodeState) {
        if s.intent == 0 {
            return;
        }
        let ident = self.ident_of(s);
        let Some(mut j) = self.journal() else { return };
        match ident {
            Some(ident) => {
                if let Err(e) = j.intent(Some(s.intent), ident, &s.key) {
                    log!("journal write failed for {}: {}", wstr::s(&s.key), e);
                }
            }
            None => log!("delete intent of {} not updated, no file ID", wstr::s(&s.key)),
        }
    }

    /// Adds one more identity to the open delete intent of a node (an `A` line of the journal),
    /// before a copy-up or a rename moves the node's entry to it (ISSUE-23). The caller holds a
    /// lock of the node while the line is written. A copy-up holds it until the move is done;
    /// a rename takes it only to write the line, so a SetDelete(false) during the rename can
    /// close the intent meanwhile (the ISSUE-11 case). Nothing to do without an
    /// intent. When the line cannot be written, a kill during the move can lose the delete, as
    /// for any journal write that fails (logged).
    fn intent_also(&self, s: &NodeState, ident: Ident, path: &[u16]) {
        if s.intent == 0 {
            return;
        }
        let Some(mut j) = self.journal() else { return };
        if let Err(e) = j.also(s.intent, ident, path) {
            log!("journal write failed for {}: {}", wstr::s(path), e);
        }
    }

    /// `intent_also` with the file ID of the file or folder at `real` (a copy in the temp folder
    /// that is about to move into place, or the upper entry that a rename is about to move; a move
    /// on the same volume keeps the file ID), once for each name in `names`.
    fn intent_also_copy(&self, s: &NodeState, real: &[u16], names: &[&[u16]]) {
        if s.intent == 0 {
            return;
        }
        match win::file_index(real) {
            Some(id) => {
                for p in names {
                    self.intent_also(s, Ident::Upper(id), p);
                }
            }
            None => log!("delete intent of {} not updated before a move, no file ID of {}", wstr::s(&s.key), wstr::s(real)),
        }
    }

    /// The open node of the main file or folder `key`, if there is one.
    fn open_node(&self, key: &[u16]) -> Option<Arc<Node>> {
        let nodes = self.nodes.lock();
        nodes.get(&upper(key)).filter(|e| !e.node.st.read().deleted).map(|e| e.node.clone())
    }

    /// SetDelete: `on` = the program asks for the delete (SetFileInformation with the delete
    /// disposition, as DeleteFile and RemoveDirectory do), `!on` = it takes the request back.
    /// Like WinFsp's file node, the disposition belongs to the node, not to the handle. A handle
    /// opened with FILE_DELETE_ON_CLOSE never calls this (it records no intent, see fs.rs).
    /// @relation(REQ-CRASH-04)
    pub fn request_delete(&self, n: &Node, on: bool) {
        if !self.has_rw {
            return;
        }
        let mut s = n.st.write();
        s.del_disp = on;
        self.sync_intent(&mut s, !n.stream.is_empty());
    }

    /// The number of open delete intents (for tests and the log).
    pub fn open_intents(&self) -> usize {
        self.journal.lock().as_ref().map_or(0, |j| j.open_count())
    }

    /// lower branches cannot see urel (whiteout of urel or an ancestor, or an opaque ancestor)
    /// @relation(REQ-DEL-01, REQ-DEL-03, REQ-FMT-03)
    pub fn lower_hidden(&self, urel: &[u16]) -> bool {
        if urel.is_empty() {
            return false;
        }
        let wo = self.wo.read();
        if wo.hidden.is_empty() && wo.opaque.is_empty() {
            return false;
        }
        let mut idx = 0;
        loop {
            let next = urel[idx..].iter().position(|&c| c == BS).map(|p| p + idx);
            let prefix = match next {
                None => urel,
                Some(n) => &urel[..n],
            };
            if wo.hidden.contains(prefix) {
                return true;
            }
            let Some(n) = next else { return false };
            if wo.opaque.contains(prefix) {
                return true;
            }
            idx = n + 1;
        }
    }
    fn lower_blocked_for_children(&self, urel: &[u16]) -> bool {
        if urel.is_empty() {
            return false;
        }
        self.lower_hidden(urel) || self.wo.read().opaque.contains(urel)
    }
    fn has_whiteouts(&self) -> bool {
        !self.wo.read().hidden.is_empty()
    }
    fn hidden_exact(&self, urel: &[u16]) -> bool {
        self.wo.read().hidden.contains(urel)
    }

    /// Writes a marker as an empty file (created again if it exists).
    /// @relation(REQ-FMT-02, REQ-FMT-03)
    fn touch_marker(&self, _g: &MetaGuard, rel: &[u16], tag: &str) -> std::io::Result<()> {
        let p = self.meta_path(rel, tag);
        for i in self.meta_root.len() + 1..p.len() {
            if p[i] == BS {
                let _ = win::create_directory(&p[..i], None);
            }
        }
        win::create_file(
            &p,
            win::GENERIC_WRITE,
            win::FILE_SHARE_READ | win::FILE_SHARE_DELETE,
            None,
            win::CREATE_ALWAYS,
            win::FILE_ATTRIBUTE_NORMAL,
        )
        .map(drop)
        .inspect_err(|e| log!("marker create failed {}: {}", wstr::s(&p), e))
    }
    fn delete_marker(&self, _g: &MetaGuard, rel: &[u16], tag: &str) {
        let p = self.meta_path(rel, tag);
        if let Err(e) = win::delete_file(&p) {
            let c = e.raw_os_error().unwrap_or(0) as u32;
            if c != ERROR_FILE_NOT_FOUND && c != ERROR_PATH_NOT_FOUND {
                log!("marker delete failed {}: {}", wstr::s(&p), e);
            }
        }
    }
    fn delete_meta_subtree(&self, _g: &MetaGuard, rel: &[u16]) {
        let d = concat(&[&self.meta_root, &[BS], rel]);
        if win::get_attributes(&d).is_some_and(|a| a & win::FILE_ATTRIBUTE_DIRECTORY != 0) {
            delete_tree(&d);
        }
        let pre = concat(&[&upper(rel), &[BS]]);
        let mut wo = self.wo.write();
        wo.hidden.retain(|k| !k.starts_with(&pre));
        wo.opaque.retain(|k| !k.starts_with(&pre));
    }
    /// Hide the lower versions of `rel`: the marker is written to disk BEFORE the in-memory set
    /// changes. Callers write it before they move or remove the upper entry of `rel`: while the
    /// upper entry is still there, the marker does not change the view (the upper entry wins,
    /// and for a folder its upper copy is complete), so a kill in between shows the old state.
    /// The markers below `rel` are dropped later, by `finish_whiteout`.
    /// @relation(REQ-COW-03, REQ-CRASH-01)
    fn write_whiteout(&self, g: &MetaGuard, rel: &[u16]) -> std::io::Result<()> {
        self.invalidate_cache();
        self.touch_marker(g, rel, HIDE_TAG)?;
        self.wo.write().hidden.insert(upper(rel));
        Ok(())
    }
    /// The rest of a whiteout, after the upper entry is gone: the markers below `rel` and an
    /// opaque marker of `rel` itself are not needed any more (the whiteout hides everything
    /// below). A kill in the middle leaves extra markers below a whiteout, which change nothing.
    fn finish_whiteout(&self, g: &MetaGuard, rel: &[u16]) {
        self.delete_meta_subtree(g, rel);
        self.clear_opaque(g, rel);
        vlog!("whiteout + {}", wstr::s(rel));
    }
    fn remove_whiteout(&self, g: &MetaGuard, rel: &[u16]) {
        self.wo.write().hidden.remove(&upper(rel));
        self.delete_marker(g, rel, HIDE_TAG);
        self.invalidate_cache();
    }
    /// Writes the opaque marker of a folder: lower content below it stays hidden.
    /// @relation(REQ-DEL-03, REQ-FMT-03)
    fn add_opaque(&self, g: &MetaGuard, rel: &[u16]) -> std::io::Result<()> {
        self.invalidate_cache();
        self.touch_marker(g, rel, OPAQUE_TAG)?;
        self.wo.write().opaque.insert(upper(rel));
        vlog!("opaque + {}", wstr::s(rel));
        Ok(())
    }
    fn clear_opaque(&self, g: &MetaGuard, rel: &[u16]) {
        let had = self.wo.write().opaque.remove(&upper(rel));
        if had {
            self.delete_marker(g, rel, OPAQUE_TAG);
        }
    }
    fn lower_has_dir(&self, upath: &[u16]) -> bool {
        (1..self.br.len()).any(|i| win::get_attr(&self.real_of(i, upath)).is_some_and(|d| d.is_dir()))
    }
    fn lower_exists(&self, upath: &[u16]) -> bool {
        (1..self.br.len()).any(|i| win::get_attr(&self.real_of(i, upath)).is_some())
    }
    /// After a new entry appeared in upper at `upath` (create, rename target) on a deleted name.
    /// Order: first the opaque marker (when a lower branch has a folder of that name), then the
    /// whiteout goes, then the markers below. So at every step something hides the old lower
    /// content below the name: first the whiteout, then the opaque marker. If the opaque marker
    /// cannot be written, the whiteout stays (the new upper entry is visible either way).
    /// @relation(REQ-DEL-03, REQ-FMT-03, REQ-CRASH-02)
    pub fn clear_whiteout_for_new_entry(&self, g: &MetaGuard, upath: &[u16]) {
        let r = rel(upath);
        let ur = upper(r);
        if !self.wo.read().hidden.contains(&ur) {
            return;
        }
        if self.lower_has_dir(upath) {
            // the old lower dir stays invisible below the new entry
            if self.add_opaque(g, r).is_err() {
                return;
            }
            crash::point("newentry.after-opaque");
        }
        self.wo.write().hidden.remove(&ur);
        self.delete_marker(g, r, HIDE_TAG);
        crash::point("newentry.after-unhide");
        self.delete_meta_subtree(g, r);
        self.invalidate_cache();
    }

    // ---------------------------------------------------------------- lookup
    /// Branch `b` has a file (a non-folder) at an ancestor of `upath`, or, with `self_too`, at
    /// `upath` itself. Such a file hides the branches below `b` for everything under it.
    ///
    /// Callers ask this only after a miss in `b` with "path not found": on NTFS a path through
    /// a file and a path through a missing folder both give that error. First the deepest
    /// prefix (the parent of `upath`, or `upath` itself with `self_too`) is asked: it exists,
    /// or it is missing in an existing folder ("file not found": every prefix above it is a
    /// folder). Only when that gives "path not found" too, the walk goes down from the first
    /// name until a prefix is missing or a file. The answer is cached for each prefix asked
    /// (like a listing), so further lookups in the same folder cost no system call while the
    /// cache is fresh. A cached `File` means "a file at this prefix or above it", a cached
    /// `Missing` "this prefix is missing, and no file is above it".
    /// @relation(ISSUE-31, REQ-MRG-02, REQ-PERF-01)
    fn file_on_path(&self, b: usize, upath: &[u16], self_too: bool) -> bool {
        if wstr::is_root(upath) {
            return false;
        }
        let limit = if self_too { upath.len() } else { upath.iter().rposition(|&c| c == BS).unwrap_or(0) };
        if limit == 0 {
            return false; // a name in the root: no prefix to ask
        }
        let cgen = self.cache_gen();
        // the cache key: the branch number, then the upper-case union path (a prefix of it is
        // the key of the same prefix of the path)
        let mut key = Vec::with_capacity(upath.len() + 1);
        key.push(b as u16);
        key.extend_from_slice(upath);
        win::upper_in_place(&mut key[1..]);
        let deep = &key[..limit + 1];
        if let Some(s) = self.path_query(deep) {
            return s == PathState::File;
        }
        let s = match win::get_attr_err(&self.real_of(b, &upath[..limit])) {
            Ok(d) if d.is_dir() => PathState::Dir,
            Ok(_) => PathState::File,
            Err(ERROR_FILE_NOT_FOUND) => PathState::Missing,
            Err(ERROR_PATH_NOT_FOUND) => match self.walk_down(b, upath, &key, limit, cgen) {
                Some(s) => s,
                None => return false,
            },
            Err(_) => return false,
        };
        self.path_store(deep, s, cgen);
        s == PathState::File
    }
    /// The walk of `file_on_path` down the prefixes above `upath[..limit]`: `File` at the first
    /// file, `Missing` at the first missing prefix. None when a call fails in another way, or
    /// when every prefix is a folder (a folder went away during the walk): nothing hides then.
    fn walk_down(&self, b: usize, upath: &[u16], key: &[u16], limit: usize, cgen: u32) -> Option<PathState> {
        for end in (1..limit).filter(|&p| upath[p] == BS) {
            let k = &key[..end + 1];
            let s = match self.path_query(k) {
                Some(s) => s,
                None => {
                    let s = match win::get_attr_err(&self.real_of(b, &upath[..end])) {
                        Ok(d) if d.is_dir() => PathState::Dir,
                        Ok(_) => PathState::File,
                        Err(ERROR_FILE_NOT_FOUND) => PathState::Missing,
                        Err(_) => return None,
                    };
                    self.path_store(k, s, cgen);
                    s
                }
            };
            if s != PathState::Dir {
                return Some(s);
            }
        }
        None
    }
    /// Notes a miss of `upath` in branch `i` with error `code`. A miss with "path not found" in
    /// branch `i` is checked only when a later branch has the name (`file_above`); bit `i` of
    /// `through` remembers it. Returns true when branch `i` is known to hide the later branches.
    fn note_miss(&self, through: &mut u64, i: usize, code: u32, upath: &[u16]) -> bool {
        if i + 1 >= self.br.len() || !matches!(code, ERROR_PATH_NOT_FOUND | ERROR_DIRECTORY) {
            return false;
        }
        if i < 64 {
            *through |= 1 << i;
            return false;
        }
        self.file_on_path(i, upath, false)
    }
    /// Whether a branch that missed with "path not found" (the bits of `through`) has a file at
    /// an ancestor of `upath`: then that file wins over the entry found in a later branch.
    fn file_above(&self, through: u64, upath: &[u16]) -> bool {
        let mut m = through;
        while m != 0 {
            if self.file_on_path(m.trailing_zeros() as usize, upath, false) {
                return true;
            }
            m &= m - 1;
        }
        false
    }

    /// The branch that wins for `upath`: the first branch in priority order that has the name,
    /// unless a whiteout hides the lower branches, or a higher branch has a file at an ancestor
    /// of `upath` (that file hides everything below its name). Names match without regard to
    /// case.
    /// @relation(REQ-MRG-02, REQ-MRG-04, REQ-DEL-01, ISSUE-31)
    pub fn lookup(&self, upath: &[u16]) -> Option<Hit> {
        if wstr::is_root(upath) {
            let real = self.real_of(0, upath);
            let data = win::get_attr(&real)?;
            return Some(Hit { branch: 0, real, data });
        }
        let r = rel(upath);
        if wstr::is_meta_rel(r) {
            return None;
        }
        match self.cache_query(upath) {
            Some(None) => return None,
            Some(Some((b, data))) => return Some(Hit { branch: b, real: self.real_of(b, upath), data }),
            None => {}
        }
        let mut lh: Option<bool> = None; // lazily computed lower_hidden
        let mut through = 0u64;
        for i in 0..self.br.len() {
            if i > 0 && self.has_rw && *lh.get_or_insert_with(|| self.lower_hidden(&upper(r))) {
                return None;
            }
            let real = self.real_of(i, upath);
            match win::get_attr_err(&real) {
                Ok(data) => {
                    if self.file_above(through, upath) {
                        return None;
                    }
                    return Some(Hit { branch: i, real, data });
                }
                Err(c) => {
                    if self.note_miss(&mut through, i, c, upath) {
                        return None;
                    }
                }
            }
        }
        None
    }

    /// Like `lookup`, but probes with a READ_CONTROL handle and also reads the security
    /// descriptor into `sd` (one CreateFile on the winning branch instead of two calls).
    /// @relation(REQ-MRG-02, ISSUE-31)
    pub fn lookup_with_sd(&self, upath: &[u16], sd: &mut [u8]) -> Option<(Hit, SdOut)> {
        let r = rel(upath);
        let root = wstr::is_root(upath);
        if !root && wstr::is_meta_rel(r) {
            return None;
        }
        let nb = if root { 1 } else { self.br.len() };
        let cgen = self.cache_gen();
        let cq = self.cache_query(upath);
        if let Some(None) = cq {
            return None;
        }
        if let Some(Some((b, data))) = cq {
            let real = self.real_of(b, upath);
            if let Some(out) = self.sd_query(&real, sd) {
                return Some((Hit { branch: b, real, data }, out));
            }
        }
        let mut lh: Option<bool> = None;
        let mut through = 0u64;
        for i in 0..nb {
            if let Some(Some((b, _))) = cq {
                if i != b {
                    continue; // the cache says which branch wins
                }
            }
            if i > 0 && self.has_rw && *lh.get_or_insert_with(|| self.lower_hidden(&upper(r))) {
                return None;
            }
            let real = self.real_of(i, upath);
            let f = match win::create_file(
                &real,
                win::READ_CONTROL | win::FILE_READ_ATTRIBUTES,
                win::SHARE_ALL,
                None,
                win::OPEN_EXISTING,
                win::FILE_FLAG_BACKUP_SEMANTICS,
            ) {
                Ok(f) => f,
                Err(e) => {
                    let c = e.raw_os_error().unwrap_or(0) as u32;
                    if matches!(c, ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND | ERROR_INVALID_NAME | ERROR_DIRECTORY) {
                        if self.note_miss(&mut through, i, c, upath) {
                            return None;
                        }
                        continue;
                    }
                    // something else (sharing, access): fall back to the path based calls
                    let Some(data) = win::get_attr(&real) else { continue };
                    if self.file_above(through, upath) {
                        return None;
                    }
                    let out = sd_by_path(&real, sd);
                    return Some((Hit { branch: i, real, data }, out));
                }
            };
            let Ok(data) = win::info_by_handle(&f) else { continue };
            if self.file_above(through, upath) {
                return None;
            }
            let out = match win::kernel_object_security(&f, sd) {
                Ok(n) => {
                    self.sd_store(&real, &sd[..n], cgen);
                    SdOut::Len(n)
                }
                Err((ERROR_INSUFFICIENT_BUFFER, need)) => SdOut::TooSmall(need),
                Err((e, _)) => SdOut::Err(w32(e)),
            };
            return Some((Hit { branch: i, real, data }, out));
        }
        None
    }

    pub fn not_found(&self, upath: &[u16]) -> FspError {
        let p = wstr::parent(upath);
        if !wstr::is_root(upath) && !wstr::is_root(&p) && !self.lookup(&p).is_some_and(|h| h.is_dir()) {
            return nt(st::OBJECT_PATH_NOT_FOUND);
        }
        nt(st::OBJECT_NAME_NOT_FOUND)
    }

    /// Enumerate the merged directory; `cb(entry, branch)` returns false to stop. A branch that
    /// has a file at the folder's name or above it ends the listing: the branches below it do
    /// not count for that folder, as in `lookup`.
    /// @relation(REQ-MRG-01, REQ-MRG-03, REQ-MRG-04, REQ-FMT-01, REQ-DEL-01, REQ-FMT-03, ISSUE-31)
    pub fn list_dir(&self, upath: &[u16], pattern: &[u16], mut cb: impl FnMut(&win::FindEntry, usize) -> bool) {
        let r = rel(upath);
        let urel = upper(r);
        let lower_blocked = self.has_rw && self.lower_blocked_for_children(&urel);
        let check_hidden = self.has_rw && self.has_whiteouts();
        let single = self.br.len() == 1;
        let mut seen: HashSet<W> = HashSet::with_capacity_and_hasher(64, Default::default());
        let meta = w(META_DIR);
        let mut ukey = W::new();
        for i in 0..self.br.len() {
            if i > 0 && lower_blocked {
                break;
            }
            let dir_real = self.real_of(i, upath);
            let mut search = dir_real.clone();
            if search.last() != Some(&BS) {
                search.push(BS);
            }
            search.extend_from_slice(pattern);
            let mut stop = false;
            let res = win::find_each(&search, true, |e| {
                let n = e.name;
                if n == [b'.' as u16] || n == [b'.' as u16, b'.' as u16] {
                    return true;
                }
                if r.is_empty() && iequals(n, &meta) {
                    return true;
                }
                if !single {
                    ukey.clear();
                    ukey.extend_from_slice(n);
                    win::upper_in_place(&mut ukey);
                    if seen.contains(&ukey) {
                        return true;
                    }
                    if i > 0 && check_hidden {
                        let full = if urel.is_empty() { ukey.clone() } else { concat(&[&urel, &[BS], &ukey]) };
                        if self.hidden_exact(&full) {
                            return true;
                        }
                    }
                    seen.insert(ukey.clone());
                }
                if !cb(e, i) {
                    stop = true;
                    return false;
                }
                true
            });
            if res.is_err() {
                if self.file_on_path(i, upath, true) {
                    break; // a file at this name or above it hides the branches below (ISSUE-31)
                }
                continue;
            }
            if stop {
                return;
            }
        }
    }
    pub fn dir_has_visible_children(&self, upath: &[u16]) -> bool {
        let mut any = false;
        self.list_dir(upath, &w("*"), |_, _| {
            any = true;
            false
        });
        any
    }

    // ---------------------------------------------------------------- file info
    pub fn node_info(&self, n: &Node) -> R<FileInfo> {
        if !n.is_dir {
            let s = n.st.read();
            if let Some(f) = &s.file {
                return info_from_handle(f, n.index);
            }
            return match win::get_attr_err(&s.real) {
                Ok(d) => Ok(info_from_data(&d, n.index)),
                Err(_) if s.deleted => Err(nt(st::FILE_DELETED)),
                Err(e) => Err(w32(e)),
            };
        }
        let (key, real) = {
            let s = n.st.read();
            (s.key.clone(), s.real.clone())
        };
        if let Some(h) = self.lookup(&key) {
            return Ok(info_from_data(&h.data, n.index));
        }
        if let Some(d) = win::get_attr(&real) {
            return Ok(info_from_data(&d, n.index));
        }
        Ok(FileInfo { file_attributes: win::FILE_ATTRIBUTE_DIRECTORY, index_number: n.index, ..Default::default() })
    }

    // ---------------------------------------------------------------- handles / nodes
    /// Opens the backing handle. A file in a lower branch is only ever opened for reading.
    /// @relation(REQ-BR-01)
    fn open_best(real: &[u16], upper_branch: bool) -> Result<(File, bool), u32> {
        const UPPER: [u32; 4] = [
            win::GENERIC_READ | win::GENERIC_WRITE,
            win::GENERIC_READ | win::FILE_WRITE_ATTRIBUTES,
            win::GENERIC_READ,
            win::FILE_READ_ATTRIBUTES | win::READ_CONTROL | win::SYNCHRONIZE,
        ];
        const LOWER: [u32; 2] = [win::GENERIC_READ, win::FILE_READ_ATTRIBUTES | win::READ_CONTROL | win::SYNCHRONIZE];
        let tries: &[u32] = if upper_branch { &UPPER } else { &LOWER };
        let mut err = 0;
        for &acc in tries {
            match win::create_file(real, acc, win::SHARE_ALL, None, win::OPEN_EXISTING, win::FILE_FLAG_BACKUP_SEMANTICS) {
                Ok(f) => return Ok((f, acc & win::GENERIC_WRITE != 0)),
                Err(e) => {
                    err = e.raw_os_error().unwrap_or(0) as u32;
                    if err != ERROR_ACCESS_DENIED && err != ERROR_SHARING_VIOLATION {
                        break;
                    }
                }
            }
        }
        Err(err)
    }

    /// open the backing handle lazily (attribute-only opens, e.g. stat, never need one)
    pub fn ensure_handle(&self, n: &Node) -> R<()> {
        if n.is_dir {
            return Ok(());
        }
        {
            let s = n.st.read();
            if s.file.is_some() {
                return Ok(());
            }
            if s.deleted {
                return Err(nt(st::FILE_DELETED));
            }
        }
        let mut s = n.st.write();
        if s.file.is_some() {
            return Ok(());
        }
        if s.deleted {
            return Err(nt(st::FILE_DELETED));
        }
        let (f, wr) = Self::open_best(&s.real, s.branch == 0 && self.has_rw).map_err(w32)?;
        s.file = Some(f);
        s.writable = wr;
        Ok(())
    }

    pub fn acquire_node(&self, key: &[u16], stream: &[u16], hit: &Hit, need_handle: bool, hit_is_fresh: bool) -> R<Arc<Node>> {
        let ukey = upper(key);
        let existing = {
            let mut nodes = self.nodes.lock();
            match nodes.get_mut(&ukey) {
                Some(e) if !e.node.st.read().deleted => {
                    e.refs += 1;
                    Some(e.node.clone())
                }
                _ => None,
            }
        };
        if let Some(n) = existing {
            if need_handle {
                if let Err(e) = self.ensure_handle(&n) {
                    self.release_node(&n);
                    return Err(e);
                }
            }
            return Ok(n);
        }
        let is_dir = stream.is_empty() && hit.is_dir();
        let main_key = &key[..key.len() - stream.len()];
        let real = concat(&[&hit.real, stream]);
        let mut file = None;
        let mut writable = false;
        if !is_dir && (need_handle || !stream.is_empty()) {
            let (f, wr) = Self::open_best(&real, hit.branch == 0 && self.has_rw).map_err(w32)?;
            file = Some(f);
            writable = wr;
        } else if !is_dir && !hit_is_fresh {
            // attribute-only open: the file must exist, but no handle is kept
            win::get_attr_err(&real).map_err(w32)?;
        }
        let mut state = NodeState::new(key.to_vec(), hit.branch, real, file, writable);
        if hit.branch == 0 && stream.is_empty() {
            state.file_id = hit.data.index; // known when the lookup opened a handle
        }
        let node = Arc::new(Node { is_dir, stream: stream.to_vec(), index: wstr::fnv(main_key), st: RwLock::new(state) });
        let raced = {
            let mut nodes = self.nodes.lock();
            match nodes.get_mut(&ukey) {
                Some(e) if !e.node.st.read().deleted => {
                    e.refs += 1;
                    Some(e.node.clone())
                }
                old => {
                    if let Some(e) = old {
                        e.node.st.write().deleted = true;
                    }
                    nodes.insert(ukey, NodeEntry { node: node.clone(), refs: 1 });
                    None
                }
            }
        };
        match raced {
            None => Ok(node),
            Some(existing) => {
                // lost a race: use the existing node (ours is dropped, closing its handle)
                if need_handle {
                    if let Err(e) = self.ensure_handle(&existing) {
                        self.release_node(&existing);
                        return Err(e);
                    }
                }
                Ok(existing)
            }
        }
    }

    /// Register a node that Create made (refs = 1); an older node with the key is retired.
    pub fn insert_new_node(&self, node: &Arc<Node>) {
        let ukey = node.st.read().ukey.clone();
        let mut nodes = self.nodes.lock();
        if let Some(old) = nodes.get(&ukey) {
            // the old node is retired: its entry is gone, so its delete intent is closed (a
            // later Close finds another node under the key and would not close it)
            let mut s = old.node.st.write();
            s.deleted = true;
            self.sync_intent(&mut s, !old.node.stream.is_empty());
        }
        nodes.insert(ukey, NodeEntry { node: node.clone(), refs: 1 });
    }

    /// Called at each Close. When the last handle of a node closes and its delete never ran,
    /// its delete intent is closed: no later Cleanup can delete it any more.
    /// @relation(REQ-CRASH-04)
    pub fn release_node(&self, n: &Arc<Node>) {
        let mut nodes = self.nodes.lock();
        let ukey = n.st.read().ukey.clone();
        let mut last = false;
        if let Some(e) = nodes.get_mut(&ukey) {
            if Arc::ptr_eq(&e.node, n) {
                e.refs -= 1;
                if e.refs == 0 {
                    nodes.remove(&ukey);
                    last = true;
                }
            }
        }
        drop(nodes);
        // a node that is no longer in the table (deleted, replaced) is freed with its last Arc
        if last {
            let mut s = n.st.write();
            if s.intent != 0 {
                s.del_disp = false;
                self.sync_intent(&mut s, false);
            }
        }
    }

    /// Create: makes a new file or folder `main` in the upper branch (the caller checked that the
    /// name is free and the parent is a folder). The parent folders are copied up first, which
    /// does not change the view. Then the new entry is created in one step, and only then the
    /// markers of a deleted name change (`clear_whiteout_for_new_entry`). Returns the handle of a
    /// new file (None for a folder).
    /// @relation(REQ-BR-02, REQ-DEL-03, REQ-CRASH-02)
    pub fn create_entry(
        &self,
        g: &MetaGuard,
        main: &[u16],
        is_dir: bool,
        file_attributes: u32,
        sd: Option<&[std::ffi::c_void]>,
    ) -> R<Option<File>> {
        self.ensure_upper_dir(g, &wstr::parent(main))?;
        let real = self.real_of(0, main);
        self.invalidate_cache();
        let mut file = None;
        if is_dir {
            win::create_directory(&real, sd).map_err(io)?;
            let a = file_attributes & !(win::FILE_ATTRIBUTE_DIRECTORY | win::FILE_ATTRIBUTE_NORMAL);
            if a != 0 {
                let _ = win::set_file_attributes(&real, a);
            }
        } else {
            let mut a = file_attributes & !win::FILE_ATTRIBUTE_DIRECTORY;
            if a == 0 {
                a = win::FILE_ATTRIBUTE_NORMAL;
            }
            file = Some(
                win::create_file(
                    &real,
                    win::GENERIC_READ | win::GENERIC_WRITE,
                    win::SHARE_ALL,
                    sd,
                    win::CREATE_NEW,
                    a | win::FILE_FLAG_BACKUP_SEMANTICS,
                )
                .map_err(io)?,
            );
        }
        crash::point("create.after-entry");
        self.clear_whiteout_for_new_entry(g, main);
        Ok(file)
    }

    // ---------------------------------------------------------------- copy-up
    fn set_basic_by_path(real: &[u16], attrs: u32, c: u64, a: u64, wt: u64) -> std::io::Result<()> {
        let f = win::create_file(
            real,
            win::FILE_WRITE_ATTRIBUTES | win::SYNCHRONIZE,
            win::SHARE_ALL,
            None,
            win::OPEN_EXISTING,
            win::FILE_FLAG_BACKUP_SEMANTICS,
        )?;
        win::set_basic(&f, attrs, c, a, wt)
    }
    pub fn set_basic_path(real: &[u16], attrs: u32, c: u64, a: u64, wt: u64) -> R<()> {
        Self::set_basic_by_path(real, attrs, c, a, wt).map_err(io)
    }

    /// make sure directory upath exists in upper (copying attributes/times from the visible lower dir)
    /// @relation(REQ-BR-02, REQ-COW-04)
    pub fn ensure_upper_dir(&self, _g: &MetaGuard, upath: &[u16]) -> R<()> {
        if wstr::is_root(upath) {
            return Ok(());
        }
        if let Some(d) = win::get_attr(&self.real_of(0, upath)) {
            return if d.is_dir() { Ok(()) } else { Err(nt(st::OBJECT_PATH_NOT_FOUND)) };
        }
        let mut pos = 1;
        loop {
            let next = upath[pos..].iter().position(|&c| c == BS).map(|p| p + pos);
            let cur = match next {
                None => upath,
                Some(n) => &upath[..n],
            };
            let mut real = self.real_of(0, cur);
            match win::get_attr(&real) {
                Some(d) => {
                    if !d.is_dir() {
                        return Err(nt(st::OBJECT_PATH_NOT_FOUND));
                    }
                }
                None => {
                    let hit = self.lookup(cur).filter(|h| h.is_dir()).ok_or_else(|| nt(st::OBJECT_PATH_NOT_FOUND))?;
                    // (c) WinFsp passes rename paths with upper-cased parent components: take the
                    // name case from the lower directory on disk, not from the request path.
                    if let Some(disk) = win::disk_name(&hit.real) {
                        let last = wstr::last_component(&real).to_vec();
                        if iequals(&disk, &last) {
                            real.truncate(real.len() - last.len());
                            real.extend_from_slice(&disk);
                        }
                    }
                    self.invalidate_cache();
                    if let Err(e) = win::create_directory(&real, None) {
                        if e.raw_os_error() != Some(ERROR_ALREADY_EXISTS as i32) {
                            return Err(io(e));
                        }
                    }
                    if let Err(e) = Self::set_basic_by_path(
                        &real,
                        hit.data.attrs & !win::FILE_ATTRIBUTE_REPARSE_POINT,
                        hit.data.ctime,
                        hit.data.atime,
                        hit.data.mtime,
                    ) {
                        log!("copy-up dir attrs failed {}: {}", wstr::s(&real), e);
                    }
                    vlog!("copy-up dir {}", wstr::s(cur));
                }
            }
            match next {
                None => break,
                Some(n) => pos = n + 1,
            }
        }
        Ok(())
    }

    /// A new temp path in the copy-up temp folder. The folder is made at mount time (it holds
    /// the journal); `copy_file_to_upper` makes it again only when it is missing.
    fn new_tmp(&self, _g: &MetaGuard) -> W {
        let dir = self.tmp_dir();
        let n = self.tmp_counter.fetch_add(1, Ordering::Relaxed) + 1;
        let t = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0);
        concat(&[&dir, &w(&format!("\\{}-{}-{}", win::current_pid(), n, t))])
    }

    /// Move `src` over `dst` (replace): MoveFileEx, and if an open target refuses it, a POSIX
    /// rename through a handle (replaces even an open target, like NTFS does for POSIX renames).
    /// @relation(REQ-COW-02, REQ-COW-07)
    fn move_replace(src: &[u16], dst: &[u16], replace: bool) -> std::io::Result<()> {
        match win::move_file(src, dst, replace) {
            Err(e) if replace && e.raw_os_error() == Some(ERROR_ACCESS_DENIED as i32) => win::rename_posix(src, dst, true),
            r => r,
        }
    }

    /// copy src_real to upper at dst_upath (atomic via temp + rename)
    /// @relation(REQ-COW-01)
    pub fn copy_file_to_upper(&self, g: &MetaGuard, src_real: &[u16], dst_upath: &[u16], with_data: bool, replace: bool) -> R<()> {
        let tmp = self.copy_to_tmp(g, src_real, dst_upath, with_data)?;
        self.place_tmp(&tmp, src_real, dst_upath, with_data, replace)
    }

    /// The first part of a copy-up: the complete copy in the temp folder (the parent folders of
    /// `dst_upath` are made in upper). Returns the temp path. Between this and `place_tmp` the
    /// caller can read the file ID of the copy (a move keeps it).
    fn copy_to_tmp(&self, g: &MetaGuard, src_real: &[u16], dst_upath: &[u16], with_data: bool) -> R<W> {
        let sd = win::get_attr_err(src_real).map_err(w32)?;
        self.ensure_upper_dir(g, &wstr::parent(dst_upath))?;
        let tmp = self.new_tmp(g);
        let make = || {
            if with_data {
                // CopyFileExW copies data, alternate data streams and attributes
                win::copy_file(src_real, &tmp, true)
            } else {
                win::create_file(&tmp, win::GENERIC_WRITE, 0, None, win::CREATE_NEW, win::FILE_ATTRIBUTE_NORMAL).map(drop)
            }
        };
        if let Err(e) = make() {
            if e.raw_os_error() != Some(ERROR_PATH_NOT_FOUND as i32) {
                return Err(io(e));
            }
            // the temp folder was removed while mounted: make it again, once
            let _ = win::create_directory(&self.tmp_dir(), None);
            make().map_err(io)?;
        }
        let mut attrs = sd.attrs & !(win::FILE_ATTRIBUTE_REPARSE_POINT | win::FILE_ATTRIBUTE_DIRECTORY);
        if attrs == 0 {
            attrs = win::FILE_ATTRIBUTE_NORMAL;
        }
        if let Err(e) = Self::set_basic_by_path(&tmp, attrs, sd.ctime, sd.atime, sd.mtime) {
            log!("copy-up attrs failed {}: {}", wstr::s(&tmp), e);
        }
        Ok(tmp)
    }

    /// The second part of a copy-up: moves the temp copy into place in one step (removes it
    /// when the move fails). The crash point `copyup.after-place` comes right after the move, so
    /// a test kill there sees every step that the caller did before this call (for a pending
    /// delete: the `A` line), and none that it does after it.
    fn place_tmp(&self, tmp: &[u16], src_real: &[u16], dst_upath: &[u16], with_data: bool, replace: bool) -> R<()> {
        let dst = self.real_of(0, dst_upath);
        crash::point("copyup.after-temp");
        self.invalidate_cache();
        if let Err(e) = Self::move_replace(tmp, &dst, replace) {
            let _ = win::set_file_attributes(tmp, win::FILE_ATTRIBUTE_NORMAL);
            let _ = win::delete_file(tmp);
            return Err(io(e));
        }
        crash::point("copyup.after-place");
        vlog!("copy-up{} {} -> {}", if with_data { "" } else { "(no data)" }, wstr::s(src_real), wstr::s(dst_upath));
        Ok(())
    }

    /// ensure the node is backed by upper; swaps the shared handle for all opens
    /// @relation(REQ-COW-01, REQ-BR-01)
    pub fn ensure_upper(&self, n: &Node, with_data: bool) -> R<()> {
        if !self.has_rw {
            return Err(nt(st::MEDIA_WRITE_PROTECTED));
        }
        {
            let s = n.st.read();
            if s.branch == 0 {
                return if s.deleted { Err(nt(st::FILE_DELETED)) } else { Ok(()) };
            }
        }
        let g = self.lock_meta();
        self.ensure_upper_locked(&g, n, with_data)
    }
    /// The copy-up itself. The new upper handle is in place before the old lower handle closes, so
    /// open views of the file keep working.
    ///
    /// A pending delete (ISSUE-23): before the copy moves into place, its file ID is written as
    /// one more identity of the node's delete intent (`intent_also_copy`); after the move the
    /// intent is written again with only the new identity. A named stream copies its main file
    /// up: the node of the main file, when one is open, then switches to the upper copy too, and
    /// its intent follows in the same way.
    /// @relation(REQ-COW-01, REQ-COW-04, REQ-COW-06, ISSUE-23)
    fn ensure_upper_locked(&self, g: &MetaGuard, n: &Node, with_data: bool) -> R<()> {
        if !self.has_rw {
            return Err(nt(st::MEDIA_WRITE_PROTECTED));
        }
        // the main file's node is looked up before any node lock is taken (the node table lock
        // always comes first)
        let main_node = if n.stream.is_empty() {
            None
        } else {
            let key = n.key();
            self.open_node(&key[..key.len() - n.stream.len()]).filter(|m| !m.is_dir)
        };
        let mut ms = main_node.as_ref().map(|m| m.st.write());
        let mut s = n.st.write();
        if s.deleted {
            return Err(nt(st::FILE_DELETED));
        }
        if s.branch == 0 {
            return Ok(());
        }
        let main_key = s.key[..s.key.len() - n.stream.len()].to_vec();
        if n.is_dir {
            if s.intent != 0 && win::get_attr(&self.real_of(0, &s.key)).is_none() {
                let key = s.key.clone();
                self.copy_up_dir_for_intent(g, &s, &key, &[&key])?;
            } else {
                self.ensure_upper_dir(g, &s.key)?;
            }
        } else {
            if n.stream.is_empty() {
                // A stream copy-up can have made the upper copy after this node looked its name
                // up (an Open that raced with it: lookup, copy-up, then acquire_node). That copy
                // holds the stream's data: use it, never copy the lower file over it.
                if win::get_attr(&self.real_of(0, &s.key)).is_some_and(|d| !d.is_dir()) {
                    self.follow_copy_up(&mut s);
                    if s.branch != 0 {
                        return Err(nt(st::ACCESS_DENIED));
                    }
                    return Ok(());
                }
                // (verifier fix) the upper copy takes the file name's case from the lower file on
                // disk, not from the opener's request path (opening Q.TXT must not rename q.txt)
                let dst = with_disk_case(&s.key, &s.real);
                let tmp = self.copy_to_tmp(g, &s.real, &dst, with_data)?;
                if s.intent != 0 {
                    self.intent_also_copy(&s, &tmp, &[&s.key]);
                }
                self.place_tmp(&tmp, &s.real, &dst, with_data, true)?;
            } else if win::get_attr(&self.real_of(0, &main_key)).is_none() {
                // copy up the whole main file (with all its streams)
                let src = self.real_of(s.branch, &main_key);
                let dst = with_disk_case(&main_key, &src);
                let tmp = self.copy_to_tmp(g, &src, &dst, true)?;
                if let Some(m) = ms.as_deref().filter(|m| m.intent != 0 && !m.deleted && m.branch != 0) {
                    self.intent_also_copy(m, &tmp, &[&m.key]);
                }
                self.place_tmp(&tmp, &src, &dst, true, true)?;
                crash::point("copyup.stream.after-move");
                if let Some(m) = ms.as_deref_mut() {
                    self.follow_copy_up(m);
                }
            }
            drop(ms.take());
            let (f, wr) = Self::open_best(&self.real_of(0, &s.key), true).map_err(w32)?;
            s.file = Some(f); // the old handle is closed here, after the new one is in place
            s.writable = wr;
        }
        crash::point("copyup.after-move");
        s.branch = 0;
        s.real = self.real_of(0, &s.key);
        s.file_id = 0;
        // a pending delete now removes the upper copy: record only its file ID
        self.relog_intent(&s);
        Ok(())
    }

    /// The node of a main file whose upper copy a named stream has just made: the node now uses
    /// that copy (a later copy-up of the node would copy the lower file over it and lose what was
    /// written to the stream), and its delete intent names only the copy.
    fn follow_copy_up(&self, m: &mut NodeState) {
        if m.deleted || m.branch == 0 {
            return;
        }
        let real = self.real_of(0, &m.key);
        if m.file.is_some() {
            match Self::open_best(&real, true) {
                Ok((f, wr)) => {
                    m.file = Some(f);
                    m.writable = wr;
                }
                Err(e) => {
                    // the node stays on the lower file; its intent keeps both identities
                    log!("reopen after a stream copy-up failed {}: {}", wstr::s(&real), e);
                    return;
                }
            }
        }
        m.branch = 0;
        m.real = real;
        m.file_id = 0;
        self.relog_intent(m);
    }

    /// Copy-up of a lower-only folder whose node has an open delete intent (ISSUE-23): the folder
    /// is made in the temp folder with the attributes and times of the lower one, its file ID is
    /// written as one more identity of the intent (for each name in `names`), and then it moves
    /// into place in one step. Without an intent, `ensure_upper_dir` makes the folder in place
    /// (cheaper, and there is nothing to record).
    fn copy_up_dir_for_intent(&self, g: &MetaGuard, s: &NodeState, key: &[u16], names: &[&[u16]]) -> R<()> {
        self.ensure_upper_dir(g, &wstr::parent(key))?;
        let lower = self.lookup(key).filter(|h| h.is_dir() && h.branch != 0).ok_or_else(|| nt(st::OBJECT_PATH_NOT_FOUND))?;
        let dst = self.real_of(0, &with_disk_case(key, &lower.real));
        let tmp = self.new_tmp(g);
        if let Err(e) = win::create_directory(&tmp, None) {
            if e.raw_os_error() != Some(ERROR_PATH_NOT_FOUND as i32) {
                return Err(io(e));
            }
            let _ = win::create_directory(&self.tmp_dir(), None);
            win::create_directory(&tmp, None).map_err(io)?;
        }
        let attrs = lower.data.attrs & !win::FILE_ATTRIBUTE_REPARSE_POINT;
        if let Err(e) = Self::set_basic_by_path(&tmp, attrs, lower.data.ctime, lower.data.atime, lower.data.mtime) {
            log!("copy-up dir attrs failed {}: {}", wstr::s(&tmp), e);
        }
        self.intent_also_copy(s, &tmp, names);
        crash::point("copyup.after-temp");
        self.invalidate_cache();
        if let Err(e) = win::move_file(&tmp, &dst, false) {
            let _ = win::remove_directory(&tmp);
            if win::get_attr(&dst).is_some_and(|d| d.is_dir()) {
                return Ok(()); // made by someone else meanwhile; the view is the same
            }
            return Err(io(e));
        }
        crash::point("copyup.after-place");
        vlog!("copy-up dir {} (pending delete)", wstr::s(key));
        Ok(())
    }
    pub fn ensure_writable(&self, n: &Node) -> R<()> {
        if n.st.read().writable {
            return Ok(());
        }
        let mut s = n.st.write();
        if s.writable {
            return Ok(());
        }
        if s.deleted {
            return Err(nt(st::FILE_DELETED));
        }
        let (f, wr) = Self::open_best(&s.real, true).map_err(w32)?;
        if !wr {
            return Err(nt(st::ACCESS_DENIED));
        }
        s.file = Some(f);
        s.writable = true;
        Ok(())
    }
    /// ensure upath (a main file) is in upper, switching any open node
    pub fn ensure_upper_path_locked(&self, g: &MetaGuard, upath: &[u16]) -> R<()> {
        let hit = self.lookup(upath).ok_or_else(|| nt(st::OBJECT_NAME_NOT_FOUND))?;
        if hit.branch == 0 {
            return Ok(());
        }
        let n = self.acquire_node(upath, &[], &hit, true, false)?;
        let r = self.ensure_upper_locked(g, &n, true);
        self.release_node(&n);
        r
    }

    /// materialize the whole visible subtree of a directory in upper
    /// @relation(REQ-COW-03)
    fn copy_up_tree(&self, g: &MetaGuard, upath: &[u16]) -> R<()> {
        self.ensure_upper_dir(g, upath)?;
        let mut ents: Vec<(W, usize, bool)> = Vec::new();
        self.list_dir(upath, &w("*"), |e, b| {
            ents.push((e.name.to_vec(), b, e.data.is_dir()));
            true
        });
        for (name, b, dir) in ents {
            let ch = wstr::child(upath, &name);
            if dir {
                self.copy_up_tree(g, &ch)?;
            } else if b != 0 {
                self.copy_file_to_upper(g, &self.real_of(b, &ch), &ch, true, false)?;
            }
        }
        Ok(())
    }

    // ---------------------------------------------------------------- delete
    /// Called from Cleanup with the delete flag. With POSIX semantics (the volume flag is set)
    /// this can happen while other handles are still open: the name goes away at once and the
    /// open handles keep the data (the backing handle is kept until the last Close).
    /// @relation(REQ-DEL-01, REQ-DEL-02, REQ-DEL-05, REQ-DEL-06)
    pub fn delete_node(&self, n: &Arc<Node>) -> R<()> {
        if !self.has_rw {
            return Err(nt(st::MEDIA_WRITE_PROTECTED));
        }
        let g = self.lock_meta();
        if n.st.read().deleted {
            return Ok(());
        }
        if !n.stream.is_empty() {
            // a named stream must be removed in upper (copy-up the main file first)
            self.ensure_upper_locked(&g, n, true)?;
            let mut s = n.st.write();
            s.file = None;
            s.deleted = true;
            self.sync_intent(&mut s, true);
            let real = s.real.clone();
            drop(s);
            self.invalidate_cache();
            return win::delete_file(&real).map_err(io);
        }
        let key = n.key();
        if n.is_dir && self.dir_has_visible_children(&key) {
            log!("delete skipped, directory not empty: {}", wstr::s(&key));
            return Err(nt(st::DIRECTORY_NOT_EMPTY));
        }
        self.remove_entry(&g, &key, n.is_dir, Some(n))?;
        let ukey = {
            let mut s = n.st.write();
            s.deleted = true;
            // the delete is complete on disk: close its intent (before the structural lock is
            // released, so a new entry of the same name cannot meet an open intent)
            self.sync_intent(&mut s, false);
            s.ukey.clone()
        };
        {
            let mut nodes = self.nodes.lock();
            if nodes.get(&ukey).is_some_and(|e| Arc::ptr_eq(&e.node, n)) {
                nodes.remove(&ukey);
            }
        }
        self.invalidate_cache();
        vlog!("delete {}", wstr::s(&key));
        Ok(())
    }

    /// Deletes the entry `key` from the merged view: the delete of `delete_node`, also used by the
    /// mount-time repair (then without a node).
    ///
    /// Order (crash safety): when a lower branch still shows the name, the whiteout marker is
    /// written BEFORE anything is removed from upper. A kill in between leaves the upper entry
    /// visible (and the lower one hidden), never the old lower version. Then the upper entry is
    /// removed in one step, then the markers below are dropped.
    /// @relation(REQ-DEL-05, REQ-CRASH-01)
    fn remove_entry(&self, g: &MetaGuard, key: &[u16], is_dir: bool, n: Option<&Node>) -> R<()> {
        self.invalidate_cache();
        let r = rel(key).to_vec();
        let lower_visible = !self.lower_hidden(&upper(&r)) && self.lower_exists(key);
        if lower_visible {
            crash::point("delete.before-whiteout");
            self.write_whiteout(g, &r).map_err(io)?;
            crash::point("delete.after-whiteout");
        }
        let ureal = self.real_of(0, key);
        if let Some(ud) = win::get_attr(&ureal) {
            if let Err(e) = self.remove_upper(n, &ureal, &ud) {
                if lower_visible {
                    self.remove_whiteout(g, &r); // roll back: nothing was deleted
                }
                log!("delete failed {}: {}", wstr::s(&ureal), e);
                return Err(io(e));
            }
        }
        if lower_visible {
            self.finish_whiteout(g, &r);
        } else if is_dir {
            self.clear_opaque(g, &r);
            self.delete_meta_subtree(g, &r);
        }
        self.invalidate_cache();
        Ok(())
    }

    /// Remove the upper entry of a node. Files: POSIX delete through a new DELETE handle (the
    /// name disappears at once and our backing handle stays valid); fallback: close the backing
    /// handle and DeleteFileW (the C++ way).
    /// @relation(REQ-DEL-06)
    fn remove_upper(&self, n: Option<&Node>, ureal: &[u16], ud: &AttrData) -> std::io::Result<()> {
        if ud.is_dir() {
            let mut r = win::remove_directory(ureal);
            if r.is_err() && ud.attrs & win::FILE_ATTRIBUTE_READONLY != 0 {
                let _ = win::set_file_attributes(ureal, win::FILE_ATTRIBUTE_DIRECTORY);
                r = win::remove_directory(ureal);
            }
            return r;
        }
        let posix = win::create_file(
            ureal,
            win::DELETE | win::SYNCHRONIZE,
            win::SHARE_ALL,
            None,
            win::OPEN_EXISTING,
            win::FILE_FLAG_BACKUP_SEMANTICS,
        )
        .and_then(|f| win::set_posix_delete(&f));
        if posix.is_ok() {
            return Ok(());
        }
        if let Some(n) = n {
            n.st.write().file = None;
        }
        let mut r = win::delete_file(ureal);
        if r.is_err() && ud.attrs & win::FILE_ATTRIBUTE_READONLY != 0 {
            let _ = win::set_file_attributes(ureal, win::FILE_ATTRIBUTE_NORMAL);
            r = win::delete_file(ureal);
        }
        r
    }

    // ---------------------------------------------------------------- rename
    /// The step that moves an entry to its new name. When a lower branch shows the old name, its
    /// whiteout is written first; if the move then fails, the whiteout is removed again.
    /// @relation(REQ-CRASH-01)
    fn move_to_new_name(&self, g: &MetaGuard, rel_old: &[u16], hide_old: bool, u_old: &[u16], u_new: &[u16], repl: bool) -> R<()> {
        if hide_old {
            self.write_whiteout(g, rel_old).map_err(io)?;
            crash::point("rename.after-whiteout");
        }
        if let Err(e) = Self::move_replace(u_old, u_new, repl) {
            if hide_old {
                self.remove_whiteout(g, rel_old);
            }
            return Err(io(e));
        }
        crash::point("rename.after-move");
        Ok(())
    }

    /// Renames through the union: lower entries are copied up (under the old name), the old name
    /// gets a whiteout, and one move gives the entry its new name.
    /// @relation(REQ-COW-02, REQ-COW-03, REQ-COW-07, REQ-CRASH-01, REQ-CRASH-02, REQ-CRASH-03, ISSUE-23)
    pub fn rename(&self, from: &[u16], to: &[u16], replace_if_exists: bool) -> R<()> {
        if !self.has_rw {
            return Err(nt(st::MEDIA_WRITE_PROTECTED));
        }
        if from.contains(&wstr::COLON) || to.contains(&wstr::COLON) {
            return Err(nt(st::INVALID_PARAMETER));
        }
        if wstr::is_meta_rel(rel(to)) {
            return Err(nt(st::ACCESS_DENIED));
        }
        let g = self.lock_meta();
        let src = self.lookup(from).ok_or_else(|| nt(st::OBJECT_NAME_NOT_FOUND))?;
        let same_name = iequals(from, to);
        if !same_name {
            if let Some(dst) = self.lookup(to) {
                if !replace_if_exists {
                    return Err(nt(st::OBJECT_NAME_COLLISION));
                }
                if dst.is_dir() {
                    return Err(nt(st::ACCESS_DENIED));
                }
            }
            if !self.lookup(&wstr::parent(to)).is_some_and(|h| h.is_dir()) {
                return Err(nt(st::OBJECT_PATH_NOT_FOUND));
            }
            if src.is_dir() && wstr::istarts_with(to, &concat(&[from, &[BS]])) {
                return Err(nt(st::INVALID_PARAMETER));
            }
        }
        let rel_old = rel(from).to_vec();
        let rel_new = rel(to).to_vec();
        let lower_had_old = !self.lower_hidden(&upper(&rel_old)) && self.lower_exists(from);
        self.ensure_upper_dir(&g, &wstr::parent(to))?;
        self.invalidate_cache();
        let u_new = self.real_of(0, to);
        let repl = replace_if_exists && !same_name;
        // Crash safety (see the crash-state table in docs\02_requirements.sdoc): the entry is
        // first made complete in upper under its OLD name (copy-up, which does not change the
        // view), then the old name gets its whiteout (no change either, the upper entry wins),
        // then ONE move takes the entry to the new name. A kill before the move shows the old
        // state, a kill after it the new state.
        //
        // A pending delete on the entry (ISSUE-23): before each move (of the copy into place, of
        // the entry to the new name) its intent gets the identity of the entry after that move
        // (an `A` line); the re-key below writes the intent again with only the new identity. So
        // the next mount after a kill finds the entry under one of the identities.
        let pending = self.open_node(from).filter(|n| n.st.read().intent != 0);
        let also = |real: &[u16], names: &[&[u16]]| {
            if let Some(n) = &pending {
                self.intent_also_copy(&n.st.read(), real, names);
            }
        };
        if src.is_dir() {
            if let Some(n) = pending.as_ref().filter(|_| win::get_attr(&self.real_of(0, from)).is_none()) {
                // a lower-only folder: made in upper through the temp folder, so that its file
                // ID is recorded before it appears
                self.copy_up_dir_for_intent(&g, &n.st.read(), from, &[from])?;
            }
            if lower_had_old {
                self.copy_up_tree(&g, from)?
            } else {
                self.ensure_upper_dir(&g, from)?
            }
            let u_old = self.real_of(0, from);
            also(&u_old, &[to]);
            if same_name {
                // case-only rename: the opaque marker first (the upper copy is complete), so the
                // markers below can go without bringing back deleted lower children
                if lower_had_old {
                    self.add_opaque(&g, &rel_new).map_err(io)?;
                    crash::point("rename.case.after-opaque");
                }
                Self::move_replace(&u_old, &u_new, false).map_err(io)?;
                crash::point("rename.after-move");
                if !lower_had_old {
                    self.clear_opaque(&g, &rel_old);
                }
                self.delete_meta_subtree(&g, &rel_old);
            } else {
                self.move_to_new_name(&g, &rel_old, lower_had_old, &u_old, &u_new, repl)?;
                self.clear_opaque(&g, &rel_old);
                self.delete_meta_subtree(&g, &rel_old);
                crash::point("rename.after-old-markers");
            }
        } else if same_name {
            // case-only rename of a file: one step
            if src.branch == 0 {
                let u_old = self.real_of(0, from);
                also(&u_old, &[to]);
                Self::move_replace(&u_old, &u_new, false).map_err(io)?;
            } else {
                let tmp = self.copy_to_tmp(&g, &src.real, to, true)?;
                also(&tmp, &[to]);
                self.place_tmp(&tmp, &src.real, to, true, true)?;
            }
        } else {
            if src.branch != 0 {
                // a lower-only file: copy it up under its OLD name first
                let dst = with_disk_case(from, &src.real);
                let tmp = self.copy_to_tmp(&g, &src.real, &dst, true)?;
                also(&tmp, &[from]);
                self.place_tmp(&tmp, &src.real, &dst, true, false)?;
                crash::point("rename.after-copyup");
            }
            let u_old = self.real_of(0, from);
            also(&u_old, &[to]);
            self.move_to_new_name(&g, &rel_old, lower_had_old, &u_old, &u_new, repl)?;
            if lower_had_old {
                self.finish_whiteout(&g, &rel_old);
            }
            crash::point("rename.after-old-markers");
        }
        if !same_name {
            self.clear_whiteout_for_new_entry(&g, to);
            if src.is_dir() && self.lower_has_dir(to) && !self.lower_hidden(&upper(&rel_new)) {
                let _ = self.add_opaque(&g, &rel_new);
            }
        }

        crash::point("rename.before-rekey");
        // re-key open nodes; each key changes under that node's write lock
        let u_from = upper(from);
        let u_to = upper(to);
        let mut nodes = self.nodes.lock();
        if !same_name {
            if let Some(v) = nodes.remove(&u_to) {
                // the replaced target is gone: a delete it waited for is done
                let mut s = v.node.st.write();
                s.deleted = true;
                self.sync_intent(&mut s, false);
            }
        }
        let moved: Vec<W> = nodes
            .keys()
            .filter(|k| {
                **k == u_from
                    || (k.len() > u_from.len() && k.starts_with(&u_from) && (k[u_from.len()] == BS || k[u_from.len()] == wstr::COLON))
            })
            .cloned()
            .collect();
        let mut entries: Vec<NodeEntry> = moved.iter().filter_map(|k| nodes.remove(k)).collect();
        for e in entries.drain(..) {
            {
                let mut s = e.node.st.write();
                let nk = concat(&[to, &s.key[from.len()..]]);
                let nr = self.real_of(0, &nk);
                if !e.node.is_dir && s.branch != 0 && s.file.is_some() {
                    match Self::open_best(&nr, true) {
                        Ok((f, wr)) => {
                            s.file = Some(f);
                            s.writable = wr;
                        }
                        Err(err) => log!("reopen after rename failed {}: {}", wstr::s(&nr), err),
                    }
                }
                s.ukey = upper(&nk);
                s.key = nk;
                s.branch = 0;
                s.real = nr;
                s.file_id = 0;
                // a pending delete of this node now removes the entry under the new name
                self.relog_intent(&s);
            }
            let k = e.node.st.read().ukey.clone();
            nodes.insert(k, e);
        }
        drop(nodes);
        vlog!("rename {} -> {}", wstr::s(from), wstr::s(to));
        Ok(())
    }

    pub fn union_path_from_branch(&self, b: usize, rel_from_root: &[u16]) -> Option<W> {
        if rel_from_root.is_empty() {
            return Some(vec![BS]);
        }
        if b == 0 && wstr::is_meta_rel(rel_from_root) {
            return None;
        }
        Some(concat(&[&[BS], rel_from_root]))
    }
}

/// `upath` with its last component spelled as the existing file `src_real` is spelled on disk
/// (only when the two names are equal ignoring case).
/// @relation(REQ-COW-04)
fn with_disk_case(upath: &[u16], src_real: &[u16]) -> W {
    let mut k = upath.to_vec();
    if let Some(disk) = win::disk_name(src_real) {
        let last = wstr::last_component(&k).to_vec();
        if iequals(&disk, &last) {
            k.truncate(k.len() - last.len());
            k.extend_from_slice(&disk);
        }
    }
    k
}

fn sd_by_path(real: &[u16], sd: &mut [u8]) -> SdOut {
    match win::file_security(real, sd) {
        Ok(n) => SdOut::Len(n),
        Err((ERROR_INSUFFICIENT_BUFFER, need)) => SdOut::TooSmall(need),
        Err((e, _)) => SdOut::Err(w32(e)),
    }
}
pub fn get_sd(real: &[u16], sd: &mut [u8]) -> SdOut {
    sd_by_path(real, sd)
}

/// Collects the `_HIDDEN~` and `_OPAQUE~` markers below `dir` (recursive).
/// @relation(REQ-DEL-04, REQ-FMT-02, REQ-FMT-03)
fn load_dir(dir: &[u16], rel_prefix: &[u16], wo: &mut Whiteouts, nh: &mut usize, no: &mut usize) {
    let mut subdirs: Vec<(W, W)> = Vec::new();
    let hide = w(HIDE_TAG);
    let opq = w(OPAQUE_TAG);
    let tmp = w(TMP_DIR);
    let _ = win::find_each(&concat(&[dir, &w("\\*")]), true, |e| {
        let name = e.name;
        if name == [b'.' as u16] || name == [b'.' as u16, b'.' as u16] {
            return true;
        }
        let r = if rel_prefix.is_empty() { name.to_vec() } else { concat(&[rel_prefix, &[BS], name]) };
        if e.data.is_dir() {
            if !(rel_prefix.is_empty() && iequals(name, &tmp)) {
                subdirs.push((concat(&[dir, &[BS], name]), r));
            }
        } else if wstr::ends_with(&r, &hide) {
            wo.hidden.insert(upper(&r[..r.len() - hide.len()]));
            *nh += 1;
        } else if wstr::ends_with(&r, &opq) {
            wo.opaque.insert(upper(&r[..r.len() - opq.len()]));
            *no += 1;
        }
        true
    });
    for (d, r) in subdirs {
        load_dir(&d, &r, wo, nh, no);
    }
}

pub fn delete_tree(dir: &[u16]) {
    let mut subdirs: Vec<W> = Vec::new();
    let mut files: Vec<W> = Vec::new();
    let _ = win::find_each(&concat(&[dir, &w("\\*")]), false, |e| {
        let name = e.name;
        if name == [b'.' as u16] || name == [b'.' as u16, b'.' as u16] {
            return true;
        }
        let p = concat(&[dir, &[BS], name]);
        if e.data.is_dir() {
            subdirs.push(p)
        } else {
            files.push(p)
        }
        true
    });
    for f in files {
        let _ = win::set_file_attributes(&f, win::FILE_ATTRIBUTE_NORMAL);
        let _ = win::delete_file(&f);
    }
    for d in subdirs {
        delete_tree(&d);
    }
    let _ = win::remove_directory(dir);
}

#[cfg(test)]
mod crash_tests;
#[cfg(test)]
mod gap_tests;
#[cfg(test)]
mod logic_tests;
#[cfg(test)]
mod prop_tests;
#[cfg(test)]
mod tests;

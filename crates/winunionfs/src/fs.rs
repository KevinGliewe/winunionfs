//! The WinFsp interface: `FileSystemContext` for one mount. All mounts share one `Union`.

use std::ffi::c_void;
use std::os::windows::fs::FileExt;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Instant;

use widestring::U16CStr;
use winfsp::filesystem::{
    DirBuffer, DirInfo, DirMarker, FileInfo, FileSecurity, FileSystemContext, ModificationDescriptor, OpenFileInfo, StreamInfo, VolumeInfo,
    WideNameInfo,
};
use winfsp::notify::{Notifier, NotifyInfo, NotifyingFileSystemContext};

use crate::union::{self, Node, R, SdOut, Union, clean_attrs, info_from_data, io, nt, st};
use crate::watch::Queue;
use crate::win::{self, W};
use crate::wstr::{self, BS, split_stream, w};
use crate::{log, memo};

/// One open handle of the union (WinFsp file context).
pub struct Desc {
    node: Arc<Node>,
    dir: DirBuffer,
    /// Opened with FILE_DELETE_ON_CLOSE. Such a handle records no delete intent; the flag only
    /// names the crash point of its Close (`close.doc-handle`, used by the check CW13). It stays
    /// false on a read-only mount, which deletes nothing, so that crash point never fires there.
    doc: bool,
}

pub struct MountFs {
    pub u: Arc<Union>,
    pub queue: Queue,
}

const FILE_DIRECTORY_FILE: u32 = 0x1;
const FILE_NON_DIRECTORY_FILE: u32 = 0x40;
const FILE_READ_DATA: u32 = 0x1;
const FILE_WRITE_DATA: u32 = 0x2;
const FILE_APPEND_DATA: u32 = 0x4;
const FILE_EXECUTE: u32 = 0x20;
const INVALID_FILE_ATTRIBUTES: u32 = u32::MAX;
const BUFFER_OVERFLOW: u32 = 0x8000_0005;
const FSP_CLEANUP_DELETE: u32 = 0x1;
const FILE_DELETE_ON_CLOSE: u32 = 0x1000;

// ------------------------------------------------------------------ --stats
pub static STATS: AtomicBool = AtomicBool::new(false);
const ST_NAMES: [&str; 6] = ["GetSecurityByName", "Open", "Create", "Close", "GetFileInfo", "ReadDirectory"];
static ST_COUNT: [AtomicU64; 6] = [const { AtomicU64::new(0) }; 6];
static ST_NANOS: [AtomicU64; 6] = [const { AtomicU64::new(0) }; 6];
struct StTimer(usize, Option<Instant>);
impl StTimer {
    fn new(k: usize) -> StTimer {
        StTimer(k, if STATS.load(Ordering::Relaxed) { Some(Instant::now()) } else { None })
    }
}
impl Drop for StTimer {
    fn drop(&mut self) {
        if let Some(t) = self.1 {
            ST_COUNT[self.0].fetch_add(1, Ordering::Relaxed);
            ST_NANOS[self.0].fetch_add(t.elapsed().as_nanos() as u64, Ordering::Relaxed);
        }
    }
}
/// `--stats`: per-operation counts and handler time, printed at shutdown.
/// @relation(REQ-CLI-04)
pub fn print_stats() {
    for i in 0..6 {
        let c = ST_COUNT[i].load(Ordering::Relaxed);
        let t = ST_NANOS[i].load(Ordering::Relaxed) as f64 / 1e9;
        log!("stats {:<18} calls {:>10}  total {:>9.3} s  avg {:>8.1} us", ST_NAMES[i], c, t, if c > 0 { t * 1e6 / c as f64 } else { 0.0 });
    }
}

fn time_set(t: u64) -> bool {
    t != 0 && t != u64::MAX
}
fn pattern_is_safe_for_win32(p: &[u16]) -> bool {
    !p.iter().any(|&c| c == b'<' as u16 || c == b'>' as u16 || c == b'"' as u16)
}
static SD_TOO_BIG_LOGGED: AtomicBool = AtomicBool::new(false);

impl MountFs {
    /// A new handle. A handle with FILE_DELETE_ON_CLOSE only remembers the flag here and writes
    /// no delete intent: WinFsp checks the share access after this callback and can still refuse
    /// the open (it then sends only a Close), and a refused open requested nothing. No later
    /// callback of such a handle writes an intent either (see `cleanup`).
    /// @relation(REQ-CRASH-04)
    fn new_desc(&self, node: Arc<Node>, create_options: u32) -> Desc {
        let doc = create_options & FILE_DELETE_ON_CLOSE != 0 && self.u.has_rw;
        Desc { node, dir: DirBuffer::new(), doc }
    }
}

/// The WinFsp callbacks of one mount. The winfsp crate calls each of them; it catches a panic
/// there and ends the request with an error status, so no panic unwinds into WinFsp.
/// @relation(REQ-CODE-03)
impl FileSystemContext for MountFs {
    type FileContext = Desc;

    /// @relation(REQ-APP-08)
    fn get_security_by_name(
        &self,
        file_name: &U16CStr,
        security_descriptor: Option<&mut [c_void]>,
        _reparse: impl FnOnce(&U16CStr) -> Option<FileSecurity>,
    ) -> R<FileSecurity> {
        let _t = StTimer::new(0);
        let u = &*self.u;
        let (main, _stream) = split_stream(file_name.as_slice());
        let (hit, sz) = match security_descriptor {
            Some(buf) => match u.lookup_with_sd(&main, win::void_bytes_mut(buf)) {
                None => {
                    memo::put(&main, None);
                    return Err(memo::not_found(u, &main));
                }
                Some((hit, out)) => {
                    memo::put(&main, Some(&hit));
                    match out {
                        SdOut::Len(n) => (hit, n),
                        SdOut::Err(e) => return Err(e),
                        SdOut::TooSmall(need) => {
                            // The crate cannot report the needed size back to WinFsp (it writes the
                            // size only on success), and WinFsp would retry with the same buffer
                            // forever. Fail safe instead of hanging or skipping the access check.
                            if !SD_TOO_BIG_LOGGED.swap(true, Ordering::Relaxed) {
                                log!(
                                    "security descriptor of {} needs {} bytes (> buffer): access denied (crate limit)",
                                    wstr::s(&main),
                                    need
                                );
                            }
                            return Err(nt(st::ACCESS_DENIED));
                        }
                    }
                }
            },
            None => match u.lookup(&main) {
                None => {
                    memo::put(&main, None);
                    return Err(memo::not_found(u, &main));
                }
                Some(hit) => {
                    memo::put(&main, Some(&hit));
                    (hit, 0)
                }
            },
        };
        Ok(FileSecurity { reparse: false, sz_security_descriptor: sz as u64, attributes: clean_attrs(hit.data.attrs) })
    }

    /// WinFsp checks share modes and byte-range locks before and around this callback. The
    /// backing handles share everything, so they never add a conflict of their own.
    /// @relation(REQ-APP-03)
    fn open(&self, file_name: &U16CStr, create_options: u32, granted_access: u32, file_info: &mut OpenFileInfo) -> R<Desc> {
        let _t = StTimer::new(1);
        let u = &*self.u;
        let (main, stream) = split_stream(file_name.as_slice());
        let hit = memo::lookup(u, &main);
        memo::clear(); // Open ends the request's lookups
        let Some(hit) = hit else { return Err(u.not_found(&main)) };
        if stream.is_empty() {
            if create_options & FILE_DIRECTORY_FILE != 0 && !hit.is_dir() {
                return Err(nt(st::NOT_A_DIRECTORY));
            }
            if create_options & FILE_NON_DIRECTORY_FILE != 0 && hit.is_dir() {
                return Err(nt(st::FILE_IS_A_DIRECTORY));
            }
        }
        let key = wstr::concat(&[&main, &stream]);
        let need_handle = granted_access & (FILE_READ_DATA | FILE_WRITE_DATA | FILE_APPEND_DATA | FILE_EXECUTE) != 0;
        let node = u.acquire_node(&key, &stream, &hit, need_handle, true)?;
        let no_handle = {
            let s = node.st.read();
            s.file.is_none() && stream.is_empty() && s.branch == hit.branch
        };
        if no_handle {
            // attribute-only open or directory: the lookup we just did is the file info
            *file_info.as_mut() = info_from_data(&hit.data, node.index);
            return Ok(self.new_desc(node, create_options));
        }
        match u.node_info(&node) {
            Ok(fi) => {
                *file_info.as_mut() = fi;
                Ok(self.new_desc(node, create_options))
            }
            Err(e) => {
                u.release_node(&node);
                Err(e)
            }
        }
    }

    /// A Close changes no delete request: the Close of a FILE_DELETE_ON_CLOSE handle is also sent
    /// for an open that WinFsp refused, and a refused open requested nothing.
    /// @relation(REQ-CRASH-04)
    fn close(&self, context: Desc) {
        let _t = StTimer::new(3);
        if context.doc {
            crate::crash::point("close.doc-handle");
        }
        self.u.release_node(&context.node);
    }

    /// New files, folders and named streams are created in the upper branch only.
    /// @relation(REQ-BR-02, REQ-DEL-03, REQ-APP-06)
    fn create(
        &self,
        file_name: &U16CStr,
        create_options: u32,
        _granted_access: u32,
        file_attributes: u32,
        security_descriptor: Option<&[c_void]>,
        _allocation_size: u64,
        _extra_buffer: Option<&[u8]>,
        _extra_buffer_is_reparse_point: bool,
        file_info: &mut OpenFileInfo,
    ) -> R<Desc> {
        let _t = StTimer::new(2);
        let u = &*self.u;
        if !u.has_rw {
            return Err(nt(st::MEDIA_WRITE_PROTECTED));
        }
        let (main, stream) = split_stream(file_name.as_slice());
        if wstr::is_meta_rel(wstr::rel(&main)) {
            return Err(nt(st::ACCESS_DENIED));
        }
        let is_dir = create_options & FILE_DIRECTORY_FILE != 0;
        let node: Arc<Node>;
        if !stream.is_empty() {
            // new named stream: main must exist; copy it up first
            let g = u.lock_meta();
            if u.lookup(&main).is_none() {
                return Err(u.not_found(&main));
            }
            u.ensure_upper_path_locked(&g, &main)?;
            u.invalidate_cache();
            let real = wstr::concat(&[&u.real_of(0, &main), &stream]);
            let f = win::create_file(
                &real,
                win::GENERIC_READ | win::GENERIC_WRITE,
                win::SHARE_ALL,
                None,
                win::CREATE_NEW,
                win::FILE_FLAG_BACKUP_SEMANTICS,
            )
            .map_err(io)?;
            let key = wstr::concat(&[&main, &stream]);
            node = Arc::new(Node {
                is_dir: false,
                stream: stream.clone(),
                index: wstr::fnv(&main),
                st: parking_lot::RwLock::new(union::NodeState::new(key, 0, real, Some(f), true)),
            });
        } else {
            let g = u.lock_meta();
            let parent = wstr::parent(&main);
            let exists = memo::lookup(u, &main).is_some();
            let parent_ok = !exists && memo::lookup(u, &parent).is_some_and(|h| h.is_dir());
            memo::clear(); // Create ends the request's lookups
            if exists {
                return Err(nt(st::OBJECT_NAME_COLLISION));
            }
            if !parent_ok {
                return Err(nt(st::OBJECT_PATH_NOT_FOUND));
            }
            let file = u.create_entry(&g, &main, is_dir, file_attributes, security_descriptor)?;
            let real = u.real_of(0, &main);
            let writable = file.is_some();
            node = Arc::new(Node {
                is_dir,
                stream: W::new(),
                index: wstr::fnv(&main),
                st: parking_lot::RwLock::new(union::NodeState::new(main.clone(), 0, real, file, writable)),
            });
            crate::vlog!("create {}{}", wstr::s(&main), if is_dir { " (dir)" } else { "" });
        }
        u.insert_new_node(&node);
        match u.node_info(&node) {
            Ok(fi) => {
                *file_info.as_mut() = fi;
                Ok(self.new_desc(node, create_options))
            }
            Err(e) => {
                u.release_node(&node);
                Err(e)
            }
        }
    }

    /// A delete happens here, when WinFsp sets the delete flag: for FILE_FLAG_DELETE_ON_CLOSE and
    /// a plain delete disposition at the Cleanup of the last handle of the file; for a POSIX
    /// delete at the Cleanup of the handle that asked for it.
    ///
    /// A delete requested with SetDelete(true) was recorded in the journal earlier, so a kill
    /// before or during this callback is finished at the next mount. A FILE_DELETE_ON_CLOSE
    /// handle records nothing, in no callback: its delete is done when this Cleanup has run. A
    /// kill before that leaves the old view (the file is still there), as on NTFS, where the
    /// name also stays until the last handle closes. PostCleanupWhenModifiedOnly is on (app.rs):
    /// WinFsp sends this callback only for a handle that changed the file or deletes it.
    /// @relation(REQ-DEL-01, REQ-DEL-06, REQ-CRASH-04)
    fn cleanup(&self, context: &Desc, _file_name: Option<&U16CStr>, flags: u32) {
        if flags & FSP_CLEANUP_DELETE == 0 {
            return;
        }
        crate::crash::point("cleanup.before-delete");
        if let Err(e) = self.u.delete_node(&context.node) {
            log!("delete failed for {}: 0x{:08x}", wstr::s(&context.node.key()), e.to_ntstatus());
        }
    }

    fn flush(&self, context: Option<&Desc>, file_info: &mut FileInfo) -> R<()> {
        let Some(d) = context else { return Ok(()) };
        {
            let s = d.node.st.read();
            if !d.node.is_dir && s.writable {
                if let Some(f) = &s.file {
                    f.sync_all().map_err(io)?;
                }
            }
        }
        *file_info = self.u.node_info(&d.node)?;
        Ok(())
    }

    fn get_file_info(&self, context: &Desc, file_info: &mut FileInfo) -> R<()> {
        let _t = StTimer::new(4);
        *file_info = self.u.node_info(&context.node)?;
        Ok(())
    }

    /// @relation(REQ-APP-08)
    fn get_security(&self, context: &Desc, security_descriptor: Option<&mut [c_void]>) -> R<u64> {
        let n = &context.node;
        let (mut real, key) = {
            let s = n.st.read();
            (s.real[..s.real.len() - n.stream.len()].to_vec(), s.key.clone())
        };
        if n.is_dir {
            if let Some(h) = self.u.lookup(&key) {
                real = h.real;
            }
        }
        let Some(buf) = security_descriptor else { return Ok(0) };
        match union::get_sd(&real, win::void_bytes_mut(buf)) {
            SdOut::Len(n) => Ok(n as u64),
            SdOut::TooSmall(_) => Err(nt(BUFFER_OVERFLOW)),
            SdOut::Err(e) => Err(e),
        }
    }

    /// @relation(REQ-APP-09)
    fn set_security(&self, context: &Desc, security_information: u32, modification_descriptor: ModificationDescriptor) -> R<()> {
        let u = &*self.u;
        let n = &context.node;
        u.invalidate_cache();
        u.ensure_upper(n, true)?;
        let key = n.key();
        let main_key = &key[..key.len() - n.stream.len()];
        win::set_file_security(&u.real_of(0, main_key), security_information, &modification_descriptor).map_err(io)
    }

    /// Overwrite (truncate on open) copies the file up without its data first.
    /// @relation(REQ-COW-01)
    fn overwrite(
        &self,
        context: &Desc,
        file_attributes: u32,
        replace_file_attributes: bool,
        _allocation_size: u64,
        _extra_buffer: Option<&[u8]>,
        file_info: &mut FileInfo,
    ) -> R<()> {
        let u = &*self.u;
        let n = &context.node;
        u.invalidate_cache();
        u.ensure_upper(n, false)?;
        u.ensure_writable(n)?;
        {
            let s = n.st.read();
            let f = s.file.as_ref().ok_or_else(|| nt(st::FILE_DELETED))?;
            if n.stream.is_empty() {
                if replace_file_attributes {
                    win::set_basic(f, if file_attributes != 0 { file_attributes } else { win::FILE_ATTRIBUTE_NORMAL }, 0, 0, 0)
                        .map_err(io)?;
                } else if file_attributes != 0 {
                    let cur = win::attribute_tag(f).map_err(io)?;
                    let want = file_attributes | cur;
                    if want != cur {
                        win::set_basic(f, want, 0, 0, 0).map_err(io)?;
                    }
                }
            }
            win::set_allocation(f, 0).map_err(io)?;
        }
        *file_info = u.node_info(n)?;
        Ok(())
    }

    /// The merged listing of a folder (see `Union::list_dir`).
    /// @relation(REQ-MRG-01)
    fn read_directory(&self, context: &Desc, pattern: Option<&U16CStr>, marker: DirMarker, buffer: &mut [u8]) -> R<u32> {
        let _t = StTimer::new(5);
        let u = &*self.u;
        let n = &context.node;
        match context.dir.acquire(marker.is_none(), None) {
            Ok(lock) => {
                let mut failure: Option<winfsp::FspError> = None;
                let mut di: DirInfo<255> = DirInfo::new();
                let star = w("*");
                let pat: &[u16] = match pattern {
                    Some(p) if pattern_is_safe_for_win32(p.as_slice()) => p.as_slice(),
                    _ => &star,
                };
                let key = n.key();
                if !wstr::is_root(&key) {
                    // "." and ".." (the FSD applies the pattern)
                    if let Ok(fi) = u.node_info(n) {
                        di.reset();
                        *di.file_info_mut() = fi;
                        let _ = di.set_name_raw(&[b'.' as u16][..]);
                        let _ = lock.write(&mut di);
                    }
                    let p = wstr::parent(&key);
                    di.reset();
                    *di.file_info_mut() = match u.lookup(&p) {
                        Some(ph) => info_from_data(&ph.data, wstr::fnv(&p)),
                        None => FileInfo { file_attributes: win::FILE_ATTRIBUTE_DIRECTORY, ..Default::default() },
                    };
                    let _ = di.set_name_raw(&[b'.' as u16, b'.' as u16][..]);
                    let _ = lock.write(&mut di);
                }
                di.reset();
                // index numbers: FNV of the upper-case union path, continued from the parent's state
                let hparent = wstr::fnv_add(wstr::FNV_START, if wstr::is_root(&key) { &[] } else { &key });
                let fill = u.cache_on && pat == star.as_slice();
                let cgen = u.cache_gen();
                let mut names: crate::wstr::HashMap<W, (usize, win::AttrData)> = Default::default();
                let mut complete = true;
                u.list_dir(&key, pat, |e, b| {
                    if fill {
                        names.insert(wstr::upper(e.name), (b, e.data));
                    }
                    if e.name.len() > 255 {
                        return true;
                    }
                    let h = wstr::fnv_finish(wstr::fnv_add(wstr::fnv_add(hparent, &[BS]), e.name));
                    // no reset(): set_name_raw sets the size, the file info is overwritten whole,
                    // and the padding stays zero from the reset above
                    *di.file_info_mut() = info_from_data(&e.data, h);
                    if di.set_name_raw(e.name).is_err() {
                        return true;
                    }
                    if let Err(err) = lock.write(&mut di) {
                        complete = false;
                        if err.to_ntstatus() < 0 {
                            failure = Some(err);
                        }
                        return false;
                    }
                    true
                });
                if fill && complete {
                    u.cache_store(wstr::upper(&key), names, cgen);
                }
                drop(lock);
                if let Some(e) = failure {
                    return Err(e);
                }
            }
            Err(e) if e.to_ntstatus() == 0 => {} // the buffer is already filled
            Err(e) => return Err(e),
        }
        Ok(context.dir.read(marker, buffer))
    }

    /// @relation(REQ-COW-03)
    fn rename(&self, _context: &Desc, file_name: &U16CStr, new_file_name: &U16CStr, replace_if_exists: bool) -> R<()> {
        self.u.rename(file_name.as_slice(), new_file_name.as_slice(), replace_if_exists)
    }

    /// Times and attributes: a real change copies a lower file up first.
    /// @relation(REQ-COW-05)
    fn set_basic_info(
        &self,
        context: &Desc,
        file_attributes: u32,
        creation_time: u64,
        last_access_time: u64,
        last_write_time: u64,
        _change_time: u64,
        file_info: &mut FileInfo,
    ) -> R<()> {
        let u = &*self.u;
        let n = &context.node;
        let cur = u.node_info(n)?;
        let want = if file_attributes == 0 { win::FILE_ATTRIBUTE_NORMAL } else { file_attributes };
        let ign = win::FILE_ATTRIBUTE_NORMAL | win::FILE_ATTRIBUTE_DIRECTORY;
        let attr_change = file_attributes != INVALID_FILE_ATTRIBUTES && (want & !ign) != (cur.file_attributes & !ign);
        let branch = n.st.read().branch;
        let change = attr_change
            || (time_set(creation_time) && creation_time != cur.creation_time)
            || (time_set(last_write_time) && last_write_time != cur.last_write_time)
            || (time_set(last_access_time) && last_access_time != cur.last_access_time && branch == 0);
        if !change {
            *file_info = cur; // no copy-up for no-op changes
            return Ok(());
        }
        u.invalidate_cache();
        u.ensure_upper(n, true)?;
        let c = if time_set(creation_time) { creation_time } else { 0 };
        let a = if time_set(last_access_time) { last_access_time } else { 0 };
        let wt = if time_set(last_write_time) { last_write_time } else { 0 };
        let mut attrs = if file_attributes == INVALID_FILE_ATTRIBUTES { 0 } else { want };
        if n.is_dir {
            if attrs != 0 {
                attrs = (attrs & !win::FILE_ATTRIBUTE_NORMAL) | win::FILE_ATTRIBUTE_DIRECTORY;
            }
            Union::set_basic_path(&u.real_of(0, &n.key()), attrs, c, a, wt)?;
        } else {
            let (ok, real) = {
                let s = n.st.read();
                if s.deleted {
                    return Err(nt(st::FILE_DELETED));
                }
                (s.file.as_ref().is_some_and(|f| win::set_basic(f, attrs, c, a, wt).is_ok()), s.real.clone())
            };
            if !ok {
                Union::set_basic_path(&real, attrs, c, a, wt)?;
            }
            // a cleared READONLY attribute may allow a writable handle now
            if attrs != 0 && attrs & win::FILE_ATTRIBUTE_READONLY == 0 {
                let _ = u.ensure_writable(n);
            }
        }
        *file_info = u.node_info(n)?;
        Ok(())
    }

    /// A folder can be deleted only when its merged listing is empty (a recursive delete removes
    /// the children first). When the checks pass, the delete intent is recorded before this
    /// returns; SetDelete(false) takes it back.
    /// @relation(REQ-DEL-02, REQ-CRASH-04)
    fn set_delete(&self, context: &Desc, _file_name: &U16CStr, delete_file: bool) -> R<()> {
        // the crate has no CanDelete; SetDelete(true) does the CanDelete checks
        let u = &*self.u;
        if !delete_file {
            u.request_delete(&context.node, false);
            return Ok(());
        }
        if !u.has_rw {
            return Err(nt(st::MEDIA_WRITE_PROTECTED));
        }
        let n = &context.node;
        if n.is_dir {
            let key = n.key();
            if wstr::is_root(&key) {
                return Err(nt(st::ACCESS_DENIED));
            }
            if u.dir_has_visible_children(&key) {
                return Err(nt(st::DIRECTORY_NOT_EMPTY));
            }
        } else {
            let fi = u.node_info(n)?;
            if n.stream.is_empty() && fi.file_attributes & win::FILE_ATTRIBUTE_READONLY != 0 {
                return Err(nt(st::CANNOT_DELETE));
            }
        }
        u.request_delete(n, true);
        crate::crash::point("setdelete.after-intent");
        Ok(())
    }

    /// A size change copies a lower file up first.
    /// @relation(REQ-COW-01)
    fn set_file_size(&self, context: &Desc, new_size: u64, set_allocation_size: bool, file_info: &mut FileInfo) -> R<()> {
        let u = &*self.u;
        let n = &context.node;
        u.ensure_handle(n)?;
        let len = {
            let s = n.st.read();
            let f = s.file.as_ref().ok_or_else(|| nt(st::FILE_DELETED))?;
            win::file_size(f).map_err(io)?
        };
        let change = if set_allocation_size { len > new_size } else { len != new_size };
        if change {
            u.invalidate_cache();
            u.ensure_upper(n, true)?;
            u.ensure_writable(n)?;
            let s = n.st.read();
            let f = s.file.as_ref().ok_or_else(|| nt(st::FILE_DELETED))?;
            if set_allocation_size { win::set_allocation(f, new_size) } else { win::set_eof(f, new_size) }.map_err(io)?;
        }
        *file_info = u.node_info(n)?;
        Ok(())
    }

    /// hot path: no path lookup; one ReadFile at an offset under a shared lock
    /// Memory-mapped reads arrive here as paging reads.
    /// @relation(REQ-MRG-05, REQ-PERF-01, REQ-APP-02)
    fn read(&self, context: &Desc, buffer: &mut [u8], offset: u64) -> R<u32> {
        let n = &context.node;
        for pass in 0..2 {
            {
                let s = n.st.read();
                if let Some(f) = &s.file {
                    return match f.seek_read(buffer, offset) {
                        Ok(0) if !buffer.is_empty() => Err(nt(st::END_OF_FILE)),
                        Ok(k) => Ok(k as u32),
                        Err(e) => Err(io(e)),
                    };
                }
                if n.is_dir {
                    return Err(nt(st::INVALID_DEVICE_REQUEST));
                }
            }
            if pass > 0 {
                break;
            }
            self.u.ensure_handle(n)?; // slow path, once: lazy handle
        }
        Err(nt(st::FILE_DELETED))
    }

    /// The first write to a lower file copies it up; every write makes the caches stale.
    /// Memory-mapped writes arrive here as paging writes.
    /// @relation(REQ-COW-01, REQ-MRG-06, REQ-APP-02)
    fn write(
        &self,
        context: &Desc,
        buffer: &[u8],
        offset: u64,
        write_to_eof: bool,
        constrained_io: bool,
        file_info: &mut FileInfo,
    ) -> R<u32> {
        let u = &*self.u;
        let n = &context.node;
        loop {
            {
                let s = n.st.read();
                if s.branch == 0 && s.writable {
                    let f = s.file.as_ref().ok_or_else(|| nt(st::FILE_DELETED))?;
                    u.invalidate_cache(); // cached sizes/times are stale now
                    let mut len = buffer.len() as u64;
                    if constrained_io {
                        let sz = win::file_size(f).map_err(io)?;
                        if offset >= sz {
                            *file_info = union_info_handle(f, n.index)?;
                            return Ok(0);
                        }
                        len = len.min(sz - offset);
                    }
                    let off = if write_to_eof { u64::MAX } else { offset };
                    let k = f.seek_write(&buffer[..len as usize], off).map_err(io)?;
                    *file_info = union_info_handle(f, n.index)?;
                    return Ok(k as u32);
                }
            }
            // slow path, once per node: copy-up and/or reopen for writing
            u.ensure_upper(n, true)?;
            u.ensure_writable(n)?;
        }
    }

    /// Reports a name in the case it has on disk.
    /// @relation(REQ-MRG-04)
    fn get_dir_info_by_name(&self, context: &Desc, file_name: &U16CStr, out: &mut DirInfo) -> R<()> {
        let u = &*self.u;
        let key = context.node.key();
        let child = wstr::child(&key, file_name.as_slice());
        let hit = u.lookup(&child).ok_or_else(|| nt(st::OBJECT_NAME_NOT_FOUND))?;
        // the on-disk case of the name
        let name = win::disk_name(&hit.real).unwrap_or_else(|| file_name.as_slice().to_vec());
        if name.len() > 255 {
            return Err(nt(st::OBJECT_NAME_INVALID));
        }
        out.reset();
        *out.file_info_mut() = info_from_data(&hit.data, wstr::fnv(&child));
        out.set_name_raw(name.as_slice())
    }

    /// @relation(REQ-APP-10)
    fn get_volume_info(&self, out: &mut VolumeInfo) -> R<()> {
        let u = &*self.u;
        let root = wstr::concat(&[&u.br[0].root, &[BS]]);
        if let Some((total, free)) = win::disk_space(&root) {
            out.total_size = total;
            out.free_size = if u.has_rw { free } else { 0 };
        }
        out.set_volume_label("UnionFS");
        Ok(())
    }

    fn set_volume_label(&self, _volume_label: &U16CStr, _volume_info: &mut VolumeInfo) -> R<()> {
        Err(nt(st::INVALID_DEVICE_REQUEST))
    }

    /// Lists the alternate data streams of a file.
    /// @relation(REQ-APP-06)
    fn get_stream_info(&self, context: &Desc, buffer: &mut [u8]) -> R<u32> {
        let n = &context.node;
        let real = {
            let s = n.st.read();
            s.real[..s.real.len() - n.stream.len()].to_vec()
        };
        let mut cursor: u32 = 0;
        let mut full = false;
        let mut si: StreamInfo<512> = StreamInfo::new();
        win::streams_each(&real, |name, size| {
            // ":name:$DATA" -> "name"; "::$DATA" -> ""
            let p = if name.is_empty() { name } else { &name[1..] };
            let len = p.iter().position(|&c| c == wstr::COLON).unwrap_or(p.len());
            si.reset();
            if si.set_name_raw(&p[..len]).is_err() {
                return true;
            }
            si.stream_size = size;
            si.stream_alloc_size = size.div_ceil(union::ALLOCATION_UNIT) * union::ALLOCATION_UNIT;
            if !si.append_to_buffer(buffer, &mut cursor) {
                full = true;
                return false;
            }
            true
        });
        if !full {
            StreamInfo::<512>::finalize_buffer(buffer, &mut cursor);
        }
        Ok(cursor)
    }
}

fn union_info_handle(f: &std::fs::File, index: u64) -> R<FileInfo> {
    let d = win::info_by_handle(f).map_err(io)?;
    let mut fi = info_from_data(&d, index);
    fi.file_size = d.size;
    fi.allocation_size = d.size.div_ceil(union::ALLOCATION_UNIT) * union::ALLOCATION_UNIT;
    Ok(fi)
}

/// Live branch changes: the crate calls `should_notify` on a timer; `notify` runs between
/// FspFileSystemNotifyBegin and FspFileSystemNotifyEnd.
/// @relation(REQ-LIVE-03)
impl NotifyingFileSystemContext<()> for MountFs {
    fn should_notify(&self) -> Option<()> {
        if self.queue.lock().is_empty() { None } else { Some(()) }
    }
    fn notify(&self, _: (), notifier: &Notifier) {
        let evs = std::mem::take(&mut *self.queue.lock());
        let mut ni: NotifyInfo<1024> = NotifyInfo::new();
        for e in evs {
            ni.reset();
            ni.filter = e.filter;
            ni.action = e.action;
            if ni.set_name_raw(e.name.as_slice()).is_ok() {
                notifier.notify(&ni);
            }
        }
    }
}

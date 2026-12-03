//! Safe wrappers around the Win32 calls the union needs.
//!
//! Almost every `unsafe` block of the program is in this module. Each wrapper takes Rust slices
//! and references (so lengths and lifetimes are checked by the compiler), builds the
//! NUL-terminated path the API wants, makes ONE Win32 call and turns the result into
//! `io::Result` / `Option`. Handles are owned by `std::fs::File` or `OwnedHandle`, so they are
//! closed exactly once, by `Drop`.
//!
//! @relation(REQ-CODE-04, scope=file)

use std::ffi::c_void;
use std::fs::File;
use std::io;
use std::mem::{size_of, zeroed};
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle, RawHandle};
use std::ptr::{null, null_mut};

use windows_sys::Win32::Foundation as F;
use windows_sys::Win32::Security as S;
use windows_sys::Win32::Storage::FileSystem as FS;
use windows_sys::Win32::System::IO;
use windows_sys::Win32::System::Threading as T;

pub type W = Vec<u16>;

/// The path with a terminating NUL, as the W-APIs want it.
#[inline]
pub fn z(p: &[u16]) -> W {
    let mut v = Vec::with_capacity(p.len() + 1);
    v.extend_from_slice(p);
    v.push(0);
    v
}

fn last_err() -> io::Error {
    io::Error::last_os_error()
}
fn ok(b: i32) -> io::Result<()> {
    if b != 0 { Ok(()) } else { Err(last_err()) }
}

/// The attributes, times and size of a file (WIN32_FILE_ATTRIBUTE_DATA, by value).
#[derive(Clone, Copy, Default, Debug)]
pub struct AttrData {
    pub attrs: u32,
    pub ctime: u64,
    pub atime: u64,
    pub mtime: u64,
    pub size: u64,
    /// The NTFS file index (file ID) when it came from a handle; 0 when unknown (a path query).
    pub index: u64,
}
impl AttrData {
    pub fn is_dir(&self) -> bool {
        self.attrs & FS::FILE_ATTRIBUTE_DIRECTORY != 0
    }
}
fn ft(f: &F::FILETIME) -> u64 {
    ((f.dwHighDateTime as u64) << 32) | f.dwLowDateTime as u64
}

/// GetFileAttributesExW: one path probe without opening a handle.
pub fn get_attr(path: &[u16]) -> Option<AttrData> {
    get_attr_err(path).ok()
}
/// Like `get_attr`, with the Win32 error on failure.
pub fn get_attr_err(path: &[u16]) -> Result<AttrData, u32> {
    let p = z(path);
    // SAFETY: WIN32_FILE_ATTRIBUTE_DATA is plain data; all-zero is a valid value.
    let mut d: FS::WIN32_FILE_ATTRIBUTE_DATA = unsafe { zeroed() };
    // SAFETY: `p` is NUL-terminated and lives for the call; `d` is a correctly sized out buffer
    // for the GetFileExInfoStandard level.
    let r =
        unsafe { FS::GetFileAttributesExW(p.as_ptr(), FS::GetFileExInfoStandard, (&mut d as *mut FS::WIN32_FILE_ATTRIBUTE_DATA).cast()) };
    if r == 0 {
        return Err(last_err().raw_os_error().unwrap_or(0) as u32);
    }
    Ok(AttrData {
        attrs: d.dwFileAttributes,
        ctime: ft(&d.ftCreationTime),
        atime: ft(&d.ftLastAccessTime),
        mtime: ft(&d.ftLastWriteTime),
        size: ((d.nFileSizeHigh as u64) << 32) | d.nFileSizeLow as u64,
        index: 0,
    })
}

/// GetFileAttributesW.
pub fn get_attributes(path: &[u16]) -> Option<u32> {
    let p = z(path);
    // SAFETY: NUL-terminated path that lives for the call.
    let a = unsafe { FS::GetFileAttributesW(p.as_ptr()) };
    if a == FS::INVALID_FILE_ATTRIBUTES { None } else { Some(a) }
}

/// GetFileInformationByHandle.
pub fn info_by_handle(f: &File) -> io::Result<AttrData> {
    // SAFETY: plain data; all-zero is a valid value.
    let mut bh: FS::BY_HANDLE_FILE_INFORMATION = unsafe { zeroed() };
    // SAFETY: `f` owns a valid handle for the duration of the call; `bh` is the out buffer.
    ok(unsafe { FS::GetFileInformationByHandle(f.as_raw_handle(), &mut bh) })?;
    Ok(AttrData {
        attrs: bh.dwFileAttributes,
        ctime: ft(&bh.ftCreationTime),
        atime: ft(&bh.ftLastAccessTime),
        mtime: ft(&bh.ftLastWriteTime),
        size: ((bh.nFileSizeHigh as u64) << 32) | bh.nFileSizeLow as u64,
        index: ((bh.nFileIndexHigh as u64) << 32) | bh.nFileIndexLow as u64,
    })
}

/// The file index (file ID) of the file or folder at `path`, through a handle that only reads
/// attributes. None when it cannot be opened. The ID stays the same across a rename on the same
/// volume and is never the ID of a different file while the first one exists.
pub fn file_index(path: &[u16]) -> Option<u64> {
    let f = create_file(path, FILE_READ_ATTRIBUTES | SYNCHRONIZE, SHARE_ALL, None, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS).ok()?;
    info_by_handle(&f).ok().map(|d| d.index)
}

/// GetFileSizeEx.
pub fn file_size(f: &File) -> io::Result<u64> {
    let mut s: i64 = 0;
    // SAFETY: valid owned handle; `s` is the out value.
    ok(unsafe { FS::GetFileSizeEx(f.as_raw_handle(), &mut s) })?;
    Ok(s as u64)
}

/// CreateFileW. `sd` is a self-relative security descriptor for a new file (from WinFsp).
pub fn create_file(path: &[u16], access: u32, share: u32, sd: Option<&[c_void]>, disposition: u32, flags: u32) -> io::Result<File> {
    let p = z(path);
    let sa = S::SECURITY_ATTRIBUTES {
        nLength: size_of::<S::SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: sd.map_or(null_mut(), |s| s.as_ptr() as *mut c_void),
        bInheritHandle: 0,
    };
    // SAFETY: NUL-terminated path; `sa` and the descriptor it points to (borrowed from the caller)
    // live for the call; the returned handle is checked and then owned by `File`.
    let h = unsafe { FS::CreateFileW(p.as_ptr(), access, share, if sd.is_some() { &sa } else { null() }, disposition, flags, null_mut()) };
    if h == F::INVALID_HANDLE_VALUE {
        return Err(last_err());
    }
    // SAFETY: `h` is a fresh, valid handle that nothing else owns.
    Ok(File::from(unsafe { OwnedHandle::from_raw_handle(h as RawHandle) }))
}

/// CreateDirectoryW with an optional security descriptor.
pub fn create_directory(path: &[u16], sd: Option<&[c_void]>) -> io::Result<()> {
    let p = z(path);
    let sa = S::SECURITY_ATTRIBUTES {
        nLength: size_of::<S::SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: sd.map_or(null_mut(), |s| s.as_ptr() as *mut c_void),
        bInheritHandle: 0,
    };
    // SAFETY: NUL-terminated path, `sa` lives for the call.
    ok(unsafe { FS::CreateDirectoryW(p.as_ptr(), if sd.is_some() { &sa } else { null() }) })
}

pub fn set_file_attributes(path: &[u16], attrs: u32) -> io::Result<()> {
    let p = z(path);
    // SAFETY: NUL-terminated path.
    ok(unsafe { FS::SetFileAttributesW(p.as_ptr(), attrs) })
}

pub fn delete_file(path: &[u16]) -> io::Result<()> {
    let p = z(path);
    // SAFETY: NUL-terminated path.
    ok(unsafe { FS::DeleteFileW(p.as_ptr()) })
}

pub fn remove_directory(path: &[u16]) -> io::Result<()> {
    let p = z(path);
    // SAFETY: NUL-terminated path.
    ok(unsafe { FS::RemoveDirectoryW(p.as_ptr()) })
}

/// SetFileInformationByHandle with a fixed-size information struct.
fn set_info<T>(f: &File, class: FS::FILE_INFO_BY_HANDLE_CLASS, info: &T) -> io::Result<()> {
    // SAFETY: `info` is a valid, initialised value of the struct that `class` requires (each
    // caller below pairs them), and its exact size is passed.
    ok(unsafe { FS::SetFileInformationByHandle(f.as_raw_handle(), class, (info as *const T).cast(), size_of::<T>() as u32) })
}

/// FileBasicInfo: 0 in a field means "do not change".
pub fn set_basic(f: &File, attrs: u32, c: u64, a: u64, w: u64) -> io::Result<()> {
    let bi = FS::FILE_BASIC_INFO {
        CreationTime: c as i64,
        LastAccessTime: a as i64,
        LastWriteTime: w as i64,
        ChangeTime: 0,
        FileAttributes: attrs,
    };
    set_info(f, FS::FileBasicInfo, &bi)
}
pub fn set_eof(f: &File, size: u64) -> io::Result<()> {
    set_info(f, FS::FileEndOfFileInfo, &FS::FILE_END_OF_FILE_INFO { EndOfFile: size as i64 })
}
pub fn set_allocation(f: &File, size: u64) -> io::Result<()> {
    set_info(f, FS::FileAllocationInfo, &FS::FILE_ALLOCATION_INFO { AllocationSize: size as i64 })
}
/// POSIX delete: the name goes away at once, open handles keep working (NTFS, Windows 10 1709+).
/// @relation(REQ-DEL-06)
pub fn set_posix_delete(f: &File) -> io::Result<()> {
    const DELETE: u32 = 0x1;
    const POSIX: u32 = 0x2;
    const IGNORE_READONLY: u32 = 0x10;
    set_info(f, FS::FileDispositionInfoEx, &FS::FILE_DISPOSITION_INFO_EX { Flags: DELETE | POSIX | IGNORE_READONLY })
}

/// FileAttributeTagInfo: the current attributes of an open file.
pub fn attribute_tag(f: &File) -> io::Result<u32> {
    // SAFETY: plain data; all-zero is a valid value.
    let mut ti: FS::FILE_ATTRIBUTE_TAG_INFO = unsafe { zeroed() };
    // SAFETY: `ti` is a correctly sized out buffer for FileAttributeTagInfo; valid owned handle.
    ok(unsafe {
        FS::GetFileInformationByHandleEx(
            f.as_raw_handle(),
            FS::FileAttributeTagInfo,
            (&mut ti as *mut FS::FILE_ATTRIBUTE_TAG_INFO).cast(),
            size_of::<FS::FILE_ATTRIBUTE_TAG_INFO>() as u32,
        )
    })?;
    Ok(ti.FileAttributes)
}

/// Rename `src` to `dst` (full paths) through a handle with FileRenameInfoEx and POSIX semantics:
/// an existing target is replaced even while it is open (with FILE_SHARE_DELETE).
/// @relation(REQ-COW-07)
pub fn rename_posix(src: &[u16], dst: &[u16], replace: bool) -> io::Result<()> {
    const REPLACE_IF_EXISTS: u32 = 0x1;
    const POSIX: u32 = 0x2;
    let f = create_file(
        src,
        DELETE | SYNCHRONIZE,
        FS::FILE_SHARE_READ | FS::FILE_SHARE_WRITE | FS::FILE_SHARE_DELETE,
        None,
        FS::OPEN_EXISTING,
        FS::FILE_FLAG_BACKUP_SEMANTICS,
    )?;
    // FILE_RENAME_INFO is variable sized: header + the name. Build it in a u64 buffer (alignment 8).
    let hdr = std::mem::offset_of!(FS::FILE_RENAME_INFO, FileName);
    let bytes = hdr + dst.len() * 2 + 2;
    let mut buf = vec![0u64; bytes.div_ceil(8)];
    let p = buf.as_mut_ptr() as *mut FS::FILE_RENAME_INFO;
    // SAFETY: `buf` is 8-aligned and at least `bytes` long, which covers the header and the
    // name written behind it; all fields are written through the raw pointer before use.
    unsafe {
        (*p).Anonymous.Flags = if replace { REPLACE_IF_EXISTS | POSIX } else { POSIX };
        (*p).RootDirectory = null_mut();
        (*p).FileNameLength = (dst.len() * 2) as u32;
        std::ptr::copy_nonoverlapping(dst.as_ptr(), (p as *mut u8).add(hdr) as *mut u16, dst.len());
    }
    // SAFETY: `buf` holds a complete FILE_RENAME_INFO of `bytes` bytes (see above).
    ok(unsafe { FS::SetFileInformationByHandle(f.as_raw_handle(), FS::FileRenameInfoEx, buf.as_ptr().cast(), bytes as u32) })
}

/// Security descriptor of an open handle (owner, group, DACL). Ok(len) or Err((status-like error, needed)).
pub fn kernel_object_security(f: &File, buf: &mut [u8]) -> Result<usize, (u32, usize)> {
    let mut need: u32 = 0;
    let info = S::OWNER_SECURITY_INFORMATION | S::GROUP_SECURITY_INFORMATION | S::DACL_SECURITY_INFORMATION;
    // SAFETY: `buf` is writable for `buf.len()` bytes; `need` is the out length.
    let r = unsafe { S::GetKernelObjectSecurity(f.as_raw_handle(), info, buf.as_mut_ptr().cast(), buf.len() as u32, &mut need) };
    if r != 0 { Ok(need as usize) } else { Err((last_err().raw_os_error().unwrap_or(0) as u32, need as usize)) }
}

/// GetFileSecurityW by path (owner, group, DACL).
pub fn file_security(path: &[u16], buf: &mut [u8]) -> Result<usize, (u32, usize)> {
    let p = z(path);
    let mut need: u32 = 0;
    let info = S::OWNER_SECURITY_INFORMATION | S::GROUP_SECURITY_INFORMATION | S::DACL_SECURITY_INFORMATION;
    // SAFETY: NUL-terminated path; `buf` is writable for `buf.len()` bytes.
    let r = unsafe { S::GetFileSecurityW(p.as_ptr(), info, buf.as_mut_ptr().cast(), buf.len() as u32, &mut need) };
    if r != 0 { Ok(need as usize) } else { Err((last_err().raw_os_error().unwrap_or(0) as u32, need as usize)) }
}

/// SetFileSecurityW with the modification descriptor that WinFsp passes to SetSecurity.
pub fn set_file_security(path: &[u16], info: u32, md: &winfsp::filesystem::ModificationDescriptor) -> io::Result<()> {
    let p = z(path);
    // SAFETY: NUL-terminated path; the descriptor pointer comes from WinFsp and is valid for the
    // duration of the SetSecurity callback, which is the only place this is called from.
    ok(unsafe { S::SetFileSecurityW(p.as_ptr(), info, md.as_mut_ptr()) })
}

/// CopyFileExW (data, alternate streams, attributes).
/// @relation(REQ-COW-01, REQ-APP-06)
pub fn copy_file(src: &[u16], dst: &[u16], fail_if_exists: bool) -> io::Result<()> {
    let s = z(src);
    let d = z(dst);
    // SAFETY: NUL-terminated paths; no progress routine, no cancel flag.
    ok(unsafe {
        FS::CopyFileExW(s.as_ptr(), d.as_ptr(), None, null(), null_mut(), if fail_if_exists { COPY_FILE_FAIL_IF_EXISTS } else { 0 })
    })
}

/// MoveFileExW.
pub fn move_file(src: &[u16], dst: &[u16], replace: bool) -> io::Result<()> {
    let s = z(src);
    let d = z(dst);
    // SAFETY: NUL-terminated paths.
    ok(unsafe { FS::MoveFileExW(s.as_ptr(), d.as_ptr(), if replace { FS::MOVEFILE_REPLACE_EXISTING } else { 0 }) })
}

/// GetDiskFreeSpaceExW: (total, free for the caller).
pub fn disk_space(path: &[u16]) -> Option<(u64, u64)> {
    let p = z(path);
    let (mut avail, mut total, mut free) = (0u64, 0u64, 0u64);
    // SAFETY: NUL-terminated path, three out values.
    let r = unsafe { FS::GetDiskFreeSpaceExW(p.as_ptr(), &mut avail, &mut total, &mut free) };
    if r != 0 { Some((total, avail)) } else { None }
}

/// One entry of a directory enumeration, borrowed from the find buffer.
pub struct FindEntry<'a> {
    pub name: &'a [u16],
    pub data: AttrData,
}

/// FindFirstFileExW / FindNextFileW over `pattern` (a full path with a wildcard or a name).
/// `f` returns false to stop. Returns Err(win32 error) when the first call fails.
pub fn find_each(pattern: &[u16], large_fetch: bool, mut f: impl FnMut(&FindEntry) -> bool) -> Result<(), u32> {
    let p = z(pattern);
    // SAFETY: plain data; all-zero is a valid value.
    let mut fd: FS::WIN32_FIND_DATAW = unsafe { zeroed() };
    // SAFETY: `fd` is a correctly sized WIN32_FIND_DATAW out buffer; NUL-terminated pattern.
    let h = unsafe {
        FS::FindFirstFileExW(
            p.as_ptr(),
            FS::FindExInfoBasic,
            (&mut fd as *mut FS::WIN32_FIND_DATAW).cast(),
            FS::FindExSearchNameMatch,
            null(),
            if large_fetch { FS::FIND_FIRST_EX_LARGE_FETCH } else { 0 },
        )
    };
    if h == F::INVALID_HANDLE_VALUE {
        return Err(last_err().raw_os_error().unwrap_or(0) as u32);
    }
    let guard = FindGuard(h);
    loop {
        let len = fd.cFileName.iter().position(|&c| c == 0).unwrap_or(fd.cFileName.len());
        let e = FindEntry {
            name: &fd.cFileName[..len],
            data: AttrData {
                attrs: fd.dwFileAttributes,
                ctime: ft(&fd.ftCreationTime),
                atime: ft(&fd.ftLastAccessTime),
                mtime: ft(&fd.ftLastWriteTime),
                size: ((fd.nFileSizeHigh as u64) << 32) | fd.nFileSizeLow as u64,
                index: 0,
            },
        };
        if !f(&e) {
            break;
        }
        // SAFETY: `guard.0` is the live find handle; `fd` is the out buffer.
        if unsafe { FS::FindNextFileW(guard.0, &mut fd) } == 0 {
            break;
        }
    }
    Ok(())
}
struct FindGuard(F::HANDLE);
impl Drop for FindGuard {
    fn drop(&mut self) {
        // SAFETY: the handle came from a successful FindFirstFileExW and is closed once.
        unsafe { FS::FindClose(self.0) };
    }
}

/// The on-disk spelling of the last component of `path`.
/// @relation(REQ-COW-04, REQ-MRG-04)
pub fn disk_name(path: &[u16]) -> Option<W> {
    let mut out = None;
    let _ = find_each(path, false, |e| {
        out = Some(e.name.to_vec());
        false
    });
    out
}

/// FindFirstStreamW / FindNextStreamW: (stream name like ":s:$DATA", size).
pub fn streams_each(path: &[u16], mut f: impl FnMut(&[u16], u64) -> bool) {
    let p = z(path);
    // SAFETY: plain data; all-zero is a valid value.
    let mut sd: FS::WIN32_FIND_STREAM_DATA = unsafe { zeroed() };
    // SAFETY: `sd` is a correctly sized WIN32_FIND_STREAM_DATA out buffer; NUL-terminated path.
    let h = unsafe { FS::FindFirstStreamW(p.as_ptr(), FS::FindStreamInfoStandard, (&mut sd as *mut FS::WIN32_FIND_STREAM_DATA).cast(), 0) };
    if h == F::INVALID_HANDLE_VALUE {
        return;
    }
    let guard = FindGuard(h);
    loop {
        let len = sd.cStreamName.iter().position(|&c| c == 0).unwrap_or(sd.cStreamName.len());
        if !f(&sd.cStreamName[..len], sd.StreamSize as u64) {
            break;
        }
        // SAFETY: live find handle, out buffer.
        if unsafe { FS::FindNextStreamW(guard.0, (&mut sd as *mut FS::WIN32_FIND_STREAM_DATA).cast()) } == 0 {
            break;
        }
    }
}

/// CharUpperBuffW in place (the same upper-casing the C++ version uses).
/// @relation(REQ-MRG-04)
pub fn upper_in_place(s: &mut [u16]) {
    if s.is_empty() {
        return;
    }
    // SAFETY: the buffer is writable for exactly `s.len()` characters.
    unsafe { windows_sys::Win32::UI::WindowsAndMessaging::CharUpperBuffW(s.as_mut_ptr(), s.len() as u32) };
}

/// CompareStringOrdinal(ignore case) == CSTR_EQUAL.
/// @relation(REQ-MRG-04)
pub fn iequals(a: &[u16], b: &[u16]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    if a.is_empty() {
        return true;
    }
    // SAFETY: both slices are valid for their (passed) lengths.
    let r = unsafe { windows_sys::Win32::Globalization::CompareStringOrdinal(a.as_ptr(), a.len() as i32, b.as_ptr(), b.len() as i32, 1) };
    r == windows_sys::Win32::Globalization::CSTR_EQUAL
}

/// Local time as "hh:mm:ss.mmm" for the log.
pub fn local_time() -> String {
    // SAFETY: plain data; all-zero is a valid value.
    let mut st: windows_sys::Win32::Foundation::SYSTEMTIME = unsafe { zeroed() };
    // SAFETY: `st` is the out buffer.
    unsafe { windows_sys::Win32::System::SystemInformation::GetLocalTime(&mut st) };
    format!("{:02}:{:02}:{:02}.{:03}", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds)
}

/// Current time as FILETIME (for the volume creation time).
pub fn now_filetime() -> u64 {
    // SAFETY: plain data; all-zero is a valid value.
    let mut f: F::FILETIME = unsafe { zeroed() };
    // SAFETY: `f` is the out buffer.
    unsafe { windows_sys::Win32::System::SystemInformation::GetSystemTimeAsFileTime(&mut f) };
    ft(&f)
}

pub fn current_pid() -> u32 {
    std::process::id()
}

// ------------------------------------------------------------------ events and processes

/// A Win32 event, closed on drop.
pub struct Event(OwnedHandle);
// The handle is a kernel object; SetEvent/Wait are thread safe.
impl Event {
    pub fn new(manual: bool, name: Option<&[u16]>) -> io::Result<Event> {
        let n = name.map(z);
        // SAFETY: optional NUL-terminated name; the handle is checked and then owned.
        let h = unsafe { T::CreateEventW(null(), manual as i32, 0, n.as_ref().map_or(null(), |v| v.as_ptr())) };
        if h.is_null() {
            return Err(last_err());
        }
        // SAFETY: fresh valid handle owned by nobody else.
        Ok(Event(unsafe { OwnedHandle::from_raw_handle(h as RawHandle) }))
    }
    pub fn open(name: &[u16]) -> Option<Event> {
        let n = z(name);
        // SAFETY: NUL-terminated name; the handle is checked and then owned.
        let h = unsafe { T::OpenEventW(T::EVENT_MODIFY_STATE, 0, n.as_ptr()) };
        if h.is_null() {
            return None;
        }
        // SAFETY: fresh valid handle.
        Some(Event(unsafe { OwnedHandle::from_raw_handle(h as RawHandle) }))
    }
    pub fn set(&self) {
        // SAFETY: valid event handle.
        unsafe { T::SetEvent(self.0.as_raw_handle()) };
    }
    pub fn reset(&self) {
        // SAFETY: valid event handle.
        unsafe { T::ResetEvent(self.0.as_raw_handle()) };
    }
    pub fn wait(&self, ms: u32) -> bool {
        // SAFETY: valid handle.
        unsafe { T::WaitForSingleObject(self.0.as_raw_handle(), ms) == F::WAIT_OBJECT_0 }
    }
    pub fn raw(&self) -> RawHandle {
        self.0.as_raw_handle()
    }
}

/// Wait until a process ends (for --stop). Returns true when it ended within `ms`.
pub fn wait_process(pid: u32, ms: u32) -> Option<bool> {
    // SAFETY: plain call; the handle is checked and then owned.
    let h = unsafe { T::OpenProcess(T::PROCESS_SYNCHRONIZE, 0, pid) };
    if h.is_null() {
        return None;
    }
    // SAFETY: fresh valid handle.
    let h = unsafe { OwnedHandle::from_raw_handle(h as RawHandle) };
    // SAFETY: valid handle.
    Some(unsafe { T::WaitForSingleObject(h.as_raw_handle(), ms) } == F::WAIT_OBJECT_0)
}

static CTRL_EVENT: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
unsafe extern "system" fn ctrl_handler(_: u32) -> i32 {
    if let Some(&h) = CTRL_EVENT.get() {
        // SAFETY: the event handle stays open for the whole process lifetime (it is leaked below).
        unsafe { T::SetEvent(h as F::HANDLE) };
    }
    1
}
/// Ctrl+C / Ctrl+Break / close set `ev`. The event is kept alive for the rest of the process.
/// @relation(REQ-CLI-03)
pub fn install_ctrl_handler(ev: &'static Event) {
    let _ = CTRL_EVENT.set(ev.raw() as usize);
    // SAFETY: `ctrl_handler` has the PHANDLER_ROUTINE signature and only touches the static event.
    unsafe { windows_sys::Win32::System::Console::SetConsoleCtrlHandler(Some(ctrl_handler), 1) };
}

// ------------------------------------------------------------------ directory change watcher

/// A recursive ReadDirectoryChangesW watch on a directory (overlapped I/O).
/// @relation(REQ-LIVE-01)
pub struct DirWatch {
    dir: File,
    /// The watched path and the file ID of the folder that the handle has open.
    root: W,
    id: u64,
    ev: Event,
    ov: Box<IO::OVERLAPPED>,
    buf: Vec<u64>, // 8-aligned buffer, DWORD alignment is what the API needs
}
pub enum WatchResult {
    /// that many bytes of FILE_NOTIFY_INFORMATION records are in `records()`
    Data(usize),
    /// the buffer overflowed: changes were lost
    Overflow,
    /// the stop event was set
    Stop,
    Error(u32),
    /// the path no longer names the watched folder: it was renamed or replaced, or its drive
    /// (for example a subst drive) went away; the watch handle still has the old folder open
    Replaced,
}
/// How often a waiting watch checks that its path still names the watched folder, in ms.
pub const WATCH_CHECK_MS: u32 = 2000;
impl DirWatch {
    pub fn new(root: &[u16], bytes: usize) -> io::Result<DirWatch> {
        let dir = create_file(
            root,
            FS::FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES,
            FS::FILE_SHARE_READ | FS::FILE_SHARE_WRITE | FS::FILE_SHARE_DELETE,
            None,
            FS::OPEN_EXISTING,
            FS::FILE_FLAG_BACKUP_SEMANTICS | FS::FILE_FLAG_OVERLAPPED,
        )?;
        let id = info_by_handle(&dir)?.index;
        // SAFETY: OVERLAPPED is plain data; all-zero is its documented initial state.
        let ov: Box<IO::OVERLAPPED> = Box::new(unsafe { zeroed() });
        Ok(DirWatch { dir, root: root.to_vec(), id, ev: Event::new(true, None)?, ov, buf: vec![0u64; bytes / 8] })
    }
    /// True while the watched path still names the folder that the handle has open (the same
    /// file ID; a rename keeps the ID with the moved folder, so a new folder at the path differs).
    pub fn path_is_watched_folder(&self) -> bool {
        file_index(&self.root) == Some(self.id)
    }
    /// Wait for the next batch of changes, or for `stop`. Every [`WATCH_CHECK_MS`] of waiting it
    /// checks [`Self::path_is_watched_folder`] and ends with `Replaced` when that is false.
    pub fn next(&mut self, stop: &Event) -> WatchResult {
        let filter = FS::FILE_NOTIFY_CHANGE_FILE_NAME
            | FS::FILE_NOTIFY_CHANGE_DIR_NAME
            | FS::FILE_NOTIFY_CHANGE_ATTRIBUTES
            | FS::FILE_NOTIFY_CHANGE_SIZE
            | FS::FILE_NOTIFY_CHANGE_LAST_WRITE
            | FS::FILE_NOTIFY_CHANGE_CREATION
            | FS::FILE_NOTIFY_CHANGE_SECURITY;
        self.ev.reset();
        // SAFETY: OVERLAPPED is plain data; reset it for the new request.
        *self.ov = unsafe { zeroed() };
        self.ov.hEvent = self.ev.raw();
        let len = (self.buf.len() * 8) as u32;
        // SAFETY: the buffer and the boxed OVERLAPPED are owned by `self` and are not touched or
        // freed until the request has completed or was cancelled AND waited for (below), so the
        // kernel never writes into freed memory.
        let r = unsafe {
            FS::ReadDirectoryChangesW(
                self.dir.as_raw_handle(),
                self.buf.as_mut_ptr().cast(),
                len,
                1,
                filter,
                null_mut(),
                &mut *self.ov,
                None,
            )
        };
        if r == 0 {
            return WatchResult::Error(last_err().raw_os_error().unwrap_or(0) as u32);
        }
        let hs = [self.ev.raw(), stop.raw()];
        let mut replaced = false;
        let wr = loop {
            // SAFETY: two valid handles.
            let wr = unsafe { T::WaitForMultipleObjects(2, hs.as_ptr(), 0, WATCH_CHECK_MS) };
            if wr != F::WAIT_TIMEOUT {
                break wr;
            }
            if !self.path_is_watched_folder() {
                replaced = true;
                break wr;
            }
        };
        let mut bytes: u32 = 0;
        if wr != F::WAIT_OBJECT_0 {
            // SAFETY: cancel our own pending request, then wait for it so the kernel is done with
            // the buffer and the OVERLAPPED before they can be dropped.
            unsafe {
                IO::CancelIoEx(self.dir.as_raw_handle(), &*self.ov);
                IO::GetOverlappedResult(self.dir.as_raw_handle(), &*self.ov, &mut bytes, 1);
            }
            return if replaced { WatchResult::Replaced } else { WatchResult::Stop };
        }
        // SAFETY: the request completed (its event is set); this only reads the result.
        if unsafe { IO::GetOverlappedResult(self.dir.as_raw_handle(), &*self.ov, &mut bytes, 0) } == 0 {
            return WatchResult::Error(last_err().raw_os_error().unwrap_or(0) as u32);
        }
        if bytes == 0 { WatchResult::Overflow } else { WatchResult::Data(bytes as usize) }
    }
    /// The records of the last `Data(n)` result, parsed safely from the byte buffer:
    /// (action, name relative to the watched directory).
    pub fn records(&self, n: usize, mut f: impl FnMut(u32, &[u16])) {
        // Viewing u64s as bytes is always valid (same memory, alignment 1).
        let bytes: &[u8] = &bytemuck_bytes(&self.buf)[..n.min(self.buf.len() * 8)];
        let rd = |o: usize| -> Option<u32> { bytes.get(o..o + 4).map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]])) };
        let mut off = 0usize;
        let mut name: Vec<u16> = Vec::new();
        loop {
            let (Some(next), Some(action), Some(nlen)) = (rd(off), rd(off + 4), rd(off + 8)) else { break };
            let start = off + 12;
            let Some(nb) = bytes.get(start..start + nlen as usize) else { break };
            name.clear();
            name.extend(nb.chunks_exact(2).map(|c| u16::from_le_bytes([c[0], c[1]])));
            f(action, &name);
            if next == 0 {
                break;
            }
            off += next as usize;
        }
    }
}
/// The crate hands security descriptor buffers to us as `&mut [c_void]` (one element per byte).
/// View them as bytes, which accept any value.
pub fn void_bytes_mut(v: &mut [c_void]) -> &mut [u8] {
    // SAFETY: c_void has size 1 and alignment 1, so the u8 slice covers exactly the same memory;
    // every bit pattern is a valid u8, and the exclusive borrow is passed through unchanged.
    unsafe { std::slice::from_raw_parts_mut(v.as_mut_ptr() as *mut u8, v.len()) }
}
fn bytemuck_bytes(v: &[u64]) -> &[u8] {
    // SAFETY: u8 has no alignment or validity requirements; the length covers exactly the same
    // memory as the u64 slice.
    unsafe { std::slice::from_raw_parts(v.as_ptr() as *const u8, v.len() * 8) }
}

// ------------------------------------------------------------------ FILE_* constants used elsewhere
pub use windows_sys::Win32::Foundation::{GENERIC_READ, GENERIC_WRITE};
pub use windows_sys::Win32::Storage::FileSystem::{
    CREATE_ALWAYS, CREATE_NEW, FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_HIDDEN, FILE_ATTRIBUTE_NORMAL, FILE_ATTRIBUTE_READONLY,
    FILE_ATTRIBUTE_REPARSE_POINT, FILE_ATTRIBUTE_SYSTEM, FILE_FLAG_BACKUP_SEMANTICS, FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE,
    FILE_SHARE_READ, FILE_SHARE_WRITE, FILE_WRITE_ATTRIBUTES, OPEN_EXISTING,
};
pub const DELETE: u32 = 0x0001_0000;
pub const READ_CONTROL: u32 = 0x0002_0000;
pub const SYNCHRONIZE: u32 = 0x0010_0000;
const COPY_FILE_FAIL_IF_EXISTS: u32 = 0x1;
pub const SHARE_ALL: u32 = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;

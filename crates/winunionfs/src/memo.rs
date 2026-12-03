//! Per-request lookup memo. One Create IRP makes WinFsp call GetSecurityByName (for the file
//! and/or its parent) and then Open or Create on the same dispatcher thread; the memo lets them
//! share their lookups (positive and negative). An entry is valid only for the request that
//! made it: the key is the request Hint AND the request's own file name, because the Hint alone
//! gets reused by later requests (a bug the C++ version hit and fixed).

use std::cell::RefCell;

use widestring::U16CStr;

use crate::union::{Hit, Union, nt, st};
use crate::win::W;
use crate::wstr;

struct Slot {
    upath: W,
    hit: Option<Hit>,
}
#[derive(Default)]
struct ReqMemo {
    hint: u64,
    req_name: W,
    slots: Vec<Slot>,
}
thread_local! {
    static MEMO: RefCell<ReqMemo> = RefCell::new(ReqMemo::default());
}

/// The Hint and file name of the current request, if it is a Create request.
/// `f` gets a name that is only valid during the call.
fn with_create_request<T>(f: impl FnOnce(u64, &[u16]) -> T) -> Option<T> {
    // SAFETY: reads the dispatcher's thread-local operation context pointer; no other effect.
    let ctx = unsafe { winfsp_sys::FspFileSystemGetOperationContext() };
    if ctx.is_null() {
        return None;
    }
    // SAFETY: a non-null context was set by the WinFsp dispatcher for this thread and stays valid
    // for the whole callback we are in (all callers are FileSystemContext callbacks). The request
    // buffer holds the NUL-terminated file name at Buffer + FileName.Offset (fsctl.h); the raw
    // pointers come from FFI, so the read past the fixed part of the struct is in bounds of the
    // request allocation.
    let (hint, name) = unsafe {
        let req = (*ctx).Request;
        if req.is_null() || (*req).Kind != winfsp_sys::FspFsctlTransactCreateKind as u32 {
            return None;
        }
        let base = (&raw const (*req).Buffer) as *const u8;
        let p = base.add((*req).FileName.Offset as usize) as *const u16;
        ((*req).Hint, U16CStr::from_ptr_str(p))
    };
    Some(f(hint, name.as_slice()))
}

fn is_current(m: &ReqMemo, hint: u64, name: &[u16]) -> bool {
    !m.slots.is_empty() && m.hint == hint && m.req_name == name
}

pub fn put(upath: &[u16], hit: Option<&Hit>) {
    let _ = with_create_request(|hint, name| {
        MEMO.with_borrow_mut(|m| {
            if !is_current(m, hint, name) {
                m.slots.clear();
                m.hint = hint;
                m.req_name.clear();
                m.req_name.extend_from_slice(name);
            }
            let slot = Slot { upath: upath.to_vec(), hit: hit.cloned() };
            if let Some(s) = m.slots.iter_mut().find(|s| s.upath == upath) {
                *s = slot;
            } else if m.slots.len() < 4 {
                m.slots.push(slot);
            } else {
                m.slots[3] = slot;
            }
        })
    });
}

pub fn clear() {
    MEMO.with_borrow_mut(|m| m.slots.clear());
}

/// lookup through the memo of the current request
/// @relation(REQ-PERF-01)
pub fn lookup(u: &Union, upath: &[u16]) -> Option<Hit> {
    let memo = with_create_request(|hint, name| {
        MEMO.with_borrow(
            |m| if is_current(m, hint, name) { m.slots.iter().find(|s| s.upath == upath).map(|s| s.hit.clone()) } else { None },
        )
    })
    .flatten();
    if let Some(h) = memo {
        return h;
    }
    let h = u.lookup(upath);
    put(upath, h.as_ref());
    h
}

pub fn not_found(u: &Union, upath: &[u16]) -> winfsp::FspError {
    let p = wstr::parent(upath);
    if !wstr::is_root(upath) && !wstr::is_root(&p) && !lookup(u, &p).is_some_and(|h| h.is_dir()) {
        return nt(st::OBJECT_PATH_NOT_FOUND);
    }
    nt(st::OBJECT_NAME_NOT_FOUND)
}

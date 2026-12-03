//! Branch watchers: a ReadDirectoryChangesW thread per branch maps each change to a union path
//! and queues a notification for every mount. The crate exposes FspFileSystemNotify only through
//! its timer API (`NotifyingFileSystemContext`), so each mount drains its queue on a short timer
//! (see `fs.rs`) instead of calling FspFileSystemNotify from the watcher thread like the C++ version.

use std::sync::Arc;
use std::thread::JoinHandle;

use parking_lot::{Mutex, RwLock};

use crate::union::Union;
use crate::win::{DirWatch, Event, W, WatchResult};
use crate::wstr;
use crate::{log, vlog};

pub struct Ev {
    pub filter: u32,
    pub action: u32,
    pub name: W,
}
pub type Queue = Arc<Mutex<Vec<Ev>>>;

/// One notification queue per mount; the watchers fill all of them.
/// @relation(REQ-LIVE-03)
#[derive(Default)]
pub struct NotifyHub {
    queues: RwLock<Vec<Queue>>,
}
impl NotifyHub {
    pub fn register(&self) -> Queue {
        let q: Queue = Arc::new(Mutex::new(Vec::new()));
        self.queues.write().push(q.clone());
        q
    }
    /// Queues the events for every mount. A queue that grows past 65536 events is emptied.
    /// @relation(REQ-MEM-01)
    fn push_all(&self, evs: &[(u32, u32, W)]) {
        for q in self.queues.read().iter() {
            let mut q = q.lock();
            if q.len() > 65536 {
                q.clear(); // nobody drains it (e.g. notifications keep failing): keep memory bounded
            }
            q.extend(evs.iter().map(|(f, a, n)| Ev { filter: *f, action: *a, name: n.clone() }));
        }
    }
}

const FILE_ACTION_ADDED: u32 = 1;
const FILE_ACTION_REMOVED: u32 = 2;
const FILE_ACTION_MODIFIED: u32 = 3;
const FILE_ACTION_RENAMED_OLD_NAME: u32 = 4;
const FILE_ACTION_RENAMED_NEW_NAME: u32 = 5;
const FILE_NOTIFY_CHANGE_FILE_NAME: u32 = 0x1;
const FILE_NOTIFY_CHANGE_DIR_NAME: u32 = 0x2;
const FILE_NOTIFY_CHANGE_ATTRIBUTES: u32 = 0x4;
const FILE_NOTIFY_CHANGE_SIZE: u32 = 0x8;
const FILE_NOTIFY_CHANGE_LAST_WRITE: u32 = 0x10;
const ERROR_NOTIFY_ENUM_DIR: u32 = 1022;

/// Starts one watcher thread per branch (the upper branch included).
/// @relation(REQ-LIVE-01, REQ-LIVE-02)
pub fn spawn(u: Arc<Union>, stop: Arc<Event>) -> Vec<JoinHandle<()>> {
    let mut v = Vec::new();
    for b in 0..u.br.len() {
        let u = u.clone();
        let stop = stop.clone();
        // the watch (with its OVERLAPPED) is created and used on its own thread only
        v.push(std::thread::spawn(move || match DirWatch::new(&u.br[b].root, 256 * 1024) {
            Ok(mut dw) => watch_thread(&u, b, &mut dw, &stop),
            Err(e) => log!("cannot watch {}: {}", wstr::s(&u.br[b].root), e),
        }));
    }
    v
}

/// Each change in a branch makes the caches stale and queues a notification with the union path.
/// @relation(REQ-LIVE-01, REQ-LIVE-02, REQ-LIVE-03)
fn watch_thread(u: &Union, b: usize, dw: &mut DirWatch, stop: &Event) {
    let mut evs: Vec<(u32, u32, W)> = Vec::new();
    loop {
        match dw.next(stop) {
            WatchResult::Stop => break,
            WatchResult::Overflow | WatchResult::Error(ERROR_NOTIFY_ENUM_DIR) => {
                u.invalidate_cache();
                vlog!("watch overflow on branch {}", b);
            }
            WatchResult::Error(e) => {
                log!("ReadDirectoryChangesW failed on branch {}: {}", b, e);
                break;
            }
            WatchResult::Data(n) => {
                u.invalidate_cache();
                evs.clear();
                dw.records(n, |action, rel| {
                    let Some(up) = u.union_path_from_branch(b, rel) else { return };
                    if wstr::is_root(&up) || up.len() > 1024 {
                        return;
                    }
                    // WinFsp wants normalized (here: upper-case) names
                    let uup = wstr::upper(&up);
                    let (filter, act) = match action {
                        FILE_ACTION_ADDED | FILE_ACTION_REMOVED | FILE_ACTION_RENAMED_OLD_NAME | FILE_ACTION_RENAMED_NEW_NAME => (
                            FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME,
                            match action {
                                FILE_ACTION_RENAMED_OLD_NAME => FILE_ACTION_REMOVED,
                                FILE_ACTION_RENAMED_NEW_NAME => FILE_ACTION_ADDED,
                                a => a,
                            },
                        ),
                        _ => {
                            (FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_ATTRIBUTES, FILE_ACTION_MODIFIED)
                        }
                    };
                    evs.push((filter, act, uup));
                });
                if !evs.is_empty() {
                    u.hub.push_all(&evs);
                }
            }
        }
    }
}

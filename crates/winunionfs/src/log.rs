//! Log to a shared, appended file or to stderr.
use parking_lot::Mutex;
use std::fs::File;
use std::io::Write;
use std::sync::atomic::{AtomicBool, Ordering};

static LOG: Mutex<Option<File>> = Mutex::new(None);
pub static VERBOSE: AtomicBool = AtomicBool::new(false);

pub fn open(path: &str) -> std::io::Result<()> {
    use std::os::windows::fs::OpenOptionsExt;
    let f = std::fs::OpenOptions::new().append(true).create(true).share_mode(crate::win::SHARE_ALL).open(path)?;
    *LOG.lock() = Some(f);
    Ok(())
}

pub fn line(msg: &str) {
    let text = format!("{} {}\n", crate::win::local_time(), msg);
    let mut g = LOG.lock();
    match g.as_mut() {
        Some(f) => {
            let _ = f.write_all(text.as_bytes());
            let _ = f.flush();
        }
        None => {
            let _ = std::io::stderr().write_all(text.as_bytes());
        }
    }
}

/// Writes every panic of the process to the log: the thread, the place and the message. Then the
/// default hook runs (it prints to stderr, which a mount started without a console does not
/// show). The log lock is only waited for 200 ms, so a panic while the log lock is held cannot
/// hang the thread.
/// @relation(ISSUE-10)
pub fn install_panic_hook() {
    let prev = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let p = info.payload();
        let msg = p.downcast_ref::<&str>().map(|s| s.to_string()).or_else(|| p.downcast_ref::<String>().cloned()).unwrap_or_default();
        let place = info.location().map(|l| format!("{}:{}", l.file(), l.line())).unwrap_or_default();
        let thread = std::thread::current();
        let text = format!("{} panic in thread {} at {}: {}\n", crate::win::local_time(), thread.name().unwrap_or("(unnamed)"), place, msg);
        if let Some(mut g) = LOG.try_lock_for(std::time::Duration::from_millis(200)) {
            if let Some(f) = g.as_mut() {
                let _ = f.write_all(text.as_bytes());
                let _ = f.flush();
            }
        }
        prev(info);
    }));
}

pub fn verbose() -> bool {
    VERBOSE.load(Ordering::Relaxed)
}

#[macro_export]
macro_rules! log {
    ($($a:tt)*) => { $crate::log::line(&format!($($a)*)) };
}
#[macro_export]
macro_rules! vlog {
    ($($a:tt)*) => { if $crate::log::verbose() { $crate::log::line(&format!($($a)*)) } };
}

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

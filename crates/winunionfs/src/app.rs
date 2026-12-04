//! The program: command line, volume parameters, hosts. This was `main.rs` in the lab version.
//! The option parsing moved to `cli.rs`; everything else is unchanged.

use std::ffi::OsString;
use std::os::windows::ffi::OsStringExt;
use std::sync::Arc;

use winfsp::host::{DebugMode, FileSystemHost, FileSystemParams, VolumeParams};

use crate::cli::{self, CliError, Command};
use crate::fs::MountFs;
use crate::union::{self, Union};
use crate::win::{self, Event, W};
use crate::wstr::{self, w};
use crate::{fs, log, watch};

/// Notification queue drain interval of the crate's timer (ms).
const NOTIFY_INTERVAL_MS: u32 = 10;

/// Prints the usage text and ends the program with exit code 2.
/// @relation(REQ-CLI-04, REQ-CLI-05)
fn usage() -> ! {
    eprint!(
        "usage: winunionfs -m MOUNTPOINT [-m MOUNTPOINT2] [--rw DIR] --ro DIR [--ro DIR ...] [options]\n\
         \x20      winunionfs --stop PID\n\
         \x20 -m X: | -m C:\\path\\to\\mnt   mount point (drive letter or a non-existing directory); repeatable,\n\
         \x20                              all mounts share one union state\n\
         \x20 --rw DIR      the read-write (upper) branch; must come first\n\
         \x20 --ro DIR      a read-only branch (priority = order on the command line)\n\
         \x20 --file-info-timeout MS   (default 1000)  --dir-info-timeout MS (default = file-info)\n\
         \x20 --volume-info-timeout MS (default 1000)  --security-timeout MS (default = file-info)\n\
         \x20 --threads N   dispatcher threads per mount (default 0 = WinFsp default)\n\
         \x20 --no-watch    no ReadDirectoryChangesW watcher (branch changes then show after the timeouts)\n\
         \x20 --no-purge    FlushAndPurgeOnCleanup=0 (faster re-reads; direct content edits of files that stay open show later)\n\
         \x20 --no-posix    do not announce POSIX unlink/rename (a file deleted while open stays visible until closed)\n\
         \x20 --verbose     log structural operations\n\
         \x20 --no-lookup-cache  do not cache which branch wins per name (cache lives at most dir-info-timeout ms)\n\
         \x20 --stats       print per-operation counts and handler time at shutdown\n\
         \x20 --log FILE    append the log to FILE instead of stderr\n\
         \x20 --test-crash-at NAME[#N]  tests only: end the process at a named crash point (see crash.rs)\n\
         \x20 --test-fault NAME[#N[+]]  tests only: a fault in the branch watchers (see fault.rs); repeatable\n\
         \x20 -d FLAGS / -D FILE        accepted for compatibility; the winfsp crate prints its debug log only when built with its \"debug\" feature\n"
    );
    std::process::exit(2)
}

/// Name of the event that `--stop PID` sets to stop the instance with that PID.
/// @relation(REQ-CLI-03)
pub fn stop_event_name(pid: u32) -> W {
    w(&format!("Local\\WinUnionFsNative-stop-{}", pid))
}

/// `--stop PID`: sets the stop event of that instance and waits until the process has ended.
/// @relation(REQ-CLI-03)
fn stop_other(pid: u32, wait_ms: u32) -> i32 {
    let Some(ev) = Event::open(&stop_event_name(pid)) else {
        eprintln!("no running instance with pid {}", pid);
        return 2;
    };
    ev.set();
    match win::wait_process(pid, wait_ms) {
        None | Some(true) => 0,
        Some(false) => 3,
    }
}

/// Settings the crate does not expose: the struct Version (without it WinFsp reads only the V0
/// part of the parameters and ignores every timeout except FileInfoTimeout) and the
/// *TimeoutValid flags.
/// @relation(REQ-CLI-04)
fn set_v1_params(vp: &mut VolumeParams) {
    // SAFETY: `VolumeParams` is `#[repr(transparent)]` over `FSP_FSCTL_VOLUME_PARAMS` in winfsp
    // 0.13.2 (the version is pinned with "=" in Cargo.toml), so the cast reinterprets the same
    // memory as its only field; the exclusive borrow of `vp` is held for the whole use.
    let raw = unsafe { &mut *(vp as *mut VolumeParams as *mut winfsp_sys::FSP_FSCTL_VOLUME_PARAMS) };
    raw.Version = std::mem::size_of::<winfsp_sys::FSP_FSCTL_VOLUME_PARAMS>() as u16;
    raw.set_VolumeInfoTimeoutValid(1);
    raw.set_DirInfoTimeoutValid(1);
    raw.set_SecurityTimeoutValid(1);
    raw.set_StreamInfoTimeoutValid(1);
}

/// Runs the program with the process command line. Never returns: it ends the process with the
/// exit code (0 = clean stop, 1 = mount failed, 2 = bad command line, 3 = `--stop` timed out,
/// 1129 = WinFsp DLL not found).
///
/// It loads WinFsp at run time, mounts every `-m` mount point on one shared `Union`, announces
/// POSIX unlink and rename, starts the branch watchers (or not, with `--no-watch`) and waits
/// for the stop event (`--stop` or Ctrl+C). The volume parameters make the union look like NTFS
/// to programs (case-insensitive, case-preserving, named streams, persistent ACLs).
/// @relation(REQ-APP-01, REQ-APP-04, REQ-CLI-02, REQ-CLI-03, REQ-DEL-06, REQ-LIVE-01, REQ-LIVE-04, REQ-SYS-01, REQ-SYS-02, ISSUE-10)
pub fn run() -> ! {
    let args: Vec<String> = std::env::args().collect();
    let is_dir = |f: &[u16]| win::get_attributes(f).is_some_and(|at| at & win::FILE_ATTRIBUTE_DIRECTORY != 0);
    let o = match cli::parse(&args, is_dir, |f| log::open(f).is_ok()) {
        Ok(Command::Mount(o)) => o,
        Ok(Command::Stop(pid)) => std::process::exit(stop_other(pid, 30000)),
        Err(CliError::Usage) => usage(),
        Err(CliError::NotADirectory(p)) => {
            eprintln!("branch is not a directory: {}", p);
            std::process::exit(2);
        }
        Err(CliError::RwNotFirst) => {
            eprintln!("--rw must be the first branch");
            std::process::exit(2);
        }
        Err(CliError::CannotOpenLog) => {
            eprintln!("cannot open log");
            std::process::exit(2);
        }
    };
    if let Some((name, nth)) = o.test_crash_at.clone() {
        crate::crash::arm(name, nth);
    }
    log::install_panic_hook();
    if o.verbose {
        log::VERBOSE.store(true, std::sync::atomic::Ordering::Relaxed);
    }
    let (fito, dito, vito, sito, threads) = (o.file_info_timeout, o.dir_info_timeout, o.volume_info_timeout, o.security_timeout, o.threads);
    let (watch, purge, stats, cache_on, posix) = (o.watch, o.purge, o.stats, o.cache_on, o.posix);
    let (mounts, branches) = (o.mounts, o.branches);
    let faults = Arc::new(crate::fault::Faults::new(o.test_faults));
    fs::STATS.store(stats, std::sync::atomic::Ordering::Relaxed);

    if winfsp::winfsp_init().is_err() {
        eprintln!("cannot load the WinFsp DLL");
        std::process::exit(1129); // ERROR_DELAY_LOAD_FAILED
    }

    let all_roots: W = branches.iter().flat_map(|b| b.root.iter().copied().chain([b'|' as u16])).collect();
    let u = Arc::new(Union::new(branches, dito as u64, cache_on));
    if u.has_rw {
        u.load_whiteouts();
    }

    let stop: &'static Event = Box::leak(Box::new(Event::new(true, Some(&stop_event_name(win::current_pid()))).expect("stop event")));
    win::install_ctrl_handler(stop);
    let stop_arc = Arc::new(Event::new(true, None).expect("event"));

    let now = win::now_filetime();
    let mut hosts: Vec<Box<dyn std::any::Any>> = Vec::new();
    let mut ok = true;
    for mp in &mounts {
        let mut vp = VolumeParams::new();
        vp.sector_size(union::ALLOCATION_UNIT as u16)
            .sectors_per_allocation_unit(1)
            .max_component_length(255)
            .volume_creation_time(now)
            .volume_serial_number(wstr::fnv(&all_roots) as u32)
            .file_info_timeout(fito)
            .volume_info_timeout(vito)
            .dir_info_timeout(dito)
            .security_timeout(sito)
            .stream_info_timeout(fito)
            .case_sensitive_search(false)
            .case_preserved_names(true)
            .unicode_on_disk(true)
            .persistent_acls(true)
            .named_streams(true)
            .read_only_volume(!u.has_rw)
            // on: WinFsp sends a Cleanup only when the handle changed the file or deletes it.
            // A FILE_DELETE_ON_CLOSE handle records no delete intent (fs.rs cleanup,
            // REQ-CRASH-04), so no Cleanup of an unchanged handle is needed.
            .post_cleanup_when_modified_only(true)
            .pass_query_directory_pattern(true)
            .pass_query_directory_filename(true)
            .flush_and_purge_on_cleanup(purge)
            .supports_posix_unlink_rename(posix && u.has_rw)
            .filesystem_name("NTFS");
        set_v1_params(&mut vp);
        let params = FileSystemParams { use_dir_info_by_name: true, volume_params: vp, debug_mode: DebugMode::none() };
        let ctx = MountFs { u: u.clone(), queue: u.hub.register() };
        let mp_os = OsString::from_wide(&w(mp));
        let r = if watch {
            FileSystemHost::<MountFs>::new_with_timer::<(), NOTIFY_INTERVAL_MS>(params, ctx).and_then(|mut h| {
                h.mount(&mp_os)?;
                h.start_with_threads(threads)?;
                Ok(Box::new(h) as Box<dyn std::any::Any>)
            })
        } else {
            FileSystemHost::<MountFs>::new_with_options(params, ctx).and_then(|mut h| {
                h.mount(&mp_os)?;
                h.start_with_threads(threads)?;
                Ok(Box::new(h) as Box<dyn std::any::Any>)
            })
        };
        match r {
            Ok(h) => {
                hosts.push(h);
                log!("mounted {}", mp);
            }
            Err(e) => {
                log!("cannot mount on {}: {:?}", mp, e);
                ok = false;
                break;
            }
        }
    }

    let watchers = if ok && watch { watch::spawn(u.clone(), stop_arc.clone(), faults) } else { watch::Watchers::none() };
    if ok {
        let desc: String = u.br.iter().map(|b| format!(" {} {}", if b.rw { "RW" } else { "RO" }, wstr::s(&b.root))).collect();
        log!(
            "READY pid={} branches:{} fileInfoTimeout={} dirInfoTimeout={} watch={} purge={} posix={} (rust)",
            win::current_pid(),
            desc,
            fito,
            dito,
            watch as u8,
            purge as u8,
            (posix && u.has_rw) as u8
        );
        stop.wait(u32::MAX);
        log!("stopping");
    }
    stop_arc.set();
    watchers.join();
    // dropping a host unmounts it, stops its dispatcher and its notify timer
    drop(hosts);
    if stats {
        fs::print_stats();
    }
    log!("stopped");
    std::process::exit(if ok { 0 } else { 1 });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stop_event_name_is_the_one_of_the_cpp_version() {
        assert_eq!(wstr::s(&stop_event_name(4711)), "Local\\WinUnionFsNative-stop-4711");
    }
}

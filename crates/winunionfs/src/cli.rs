//! Command line parsing. This code was part of `main` in the lab version. It moved here without a
//! change in behaviour, so that unit tests can call it. The two checks that touch the system (is
//! a branch a directory, can the log file be opened) come in as closures, in the same order as
//! before.

use crate::union::Branch;
use crate::win::W;
use crate::wstr::{self, w};

/// The settings for a mount, with the defaults of the lab version applied.
/// @relation(REQ-CLI-04)
pub struct Options {
    pub mounts: Vec<String>,
    pub branches: Vec<Branch>,
    pub file_info_timeout: u32,
    pub dir_info_timeout: u32,
    pub volume_info_timeout: u32,
    pub security_timeout: u32,
    pub threads: u32,
    pub watch: bool,
    pub purge: bool,
    pub stats: bool,
    pub cache_on: bool,
    pub posix: bool,
    pub verbose: bool,
    /// `--test-crash-at NAME[#N]`: the crash point and the hit on which the process ends (see
    /// `crash.rs`). `--test-crash-in-delete` is the older name of `delete.after-whiteout`. None
    /// in normal use.
    pub test_crash_at: Option<(String, u32)>,
    /// `--test-fault NAME[#N[+]]`, repeatable: faults in the branch watchers (see `fault.rs`).
    /// Empty in normal use. Without a watcher (`--no-watch`) they do nothing.
    pub test_faults: Vec<crate::fault::Spec>,
}

/// What the command line asks for.
pub enum Command {
    /// Mount the union.
    Mount(Options),
    /// `--stop PID`: stop a running instance.
    Stop(u32),
}

/// Why the command line was refused. Each one ends the program with exit code 2.
#[derive(Debug, PartialEq, Eq)]
pub enum CliError {
    /// Unknown option, missing value, bad number, or no mount point or branch: print the usage.
    Usage,
    /// The argument of `--rw` or `--ro` is not an existing directory.
    NotADirectory(String),
    /// `--rw` came after a `--ro`.
    RwNotFirst,
    /// The file of `--log` could not be opened.
    CannotOpenLog,
}

/// Parses the command line. `args[0]` is the program name. `is_dir` gets the full branch path
/// (see [`full_branch_path`]). `open_log` gets the argument of `--log` and returns false when the
/// file cannot be opened. `--stop` ends the parsing at once, as before.
/// @relation(REQ-CLI-01, REQ-CLI-02, REQ-CLI-03, REQ-CLI-04, REQ-CLI-05, REQ-LIVE-04, REQ-CRASH-05, ISSUE-05, ISSUE-10)
pub fn parse(args: &[String], is_dir: impl Fn(&[u16]) -> bool, mut open_log: impl FnMut(&str) -> bool) -> Result<Command, CliError> {
    let mut mounts: Vec<String> = Vec::new();
    let mut branches: Vec<Branch> = Vec::new();
    let (mut fito, mut dito, mut vito, mut sito, mut threads) = (1000u32, u32::MAX, 1000u32, u32::MAX, 0u32);
    let (mut watch, mut purge, mut stats, mut cache_on, mut posix) = (true, true, false, true, true);
    let mut verbose = false;
    let mut test_crash_at: Option<(String, u32)> = None;
    let mut test_faults: Vec<crate::fault::Spec> = Vec::new();
    let mut i = 1;
    let next = |i: &mut usize| -> Result<String, CliError> {
        if *i + 1 >= args.len() {
            return Err(CliError::Usage);
        }
        *i += 1;
        Ok(args[*i].clone())
    };
    let num = |s: String| -> Result<u32, CliError> { s.parse().map_err(|_| CliError::Usage) };
    while i < args.len() {
        match args[i].as_str() {
            "-m" => mounts.push(next(&mut i)?),
            a @ ("--rw" | "--ro") => {
                let rw = a == "--rw";
                let p = next(&mut i)?;
                let fp = full_branch_path(&p);
                match &fp {
                    Some(f) if is_dir(f) => {}
                    _ => return Err(CliError::NotADirectory(p)),
                }
                if rw && !branches.is_empty() {
                    return Err(CliError::RwNotFirst);
                }
                branches.push(Branch { root: fp.unwrap_or_default(), rw });
            }
            "--file-info-timeout" => fito = num(next(&mut i)?)?,
            "--dir-info-timeout" => dito = num(next(&mut i)?)?,
            "--volume-info-timeout" => vito = num(next(&mut i)?)?,
            "--security-timeout" => sito = num(next(&mut i)?)?,
            "--threads" => threads = num(next(&mut i)?)?,
            "--no-watch" => watch = false,
            "--stats" => stats = true,
            "--no-lookup-cache" => cache_on = false,
            "--no-purge" => purge = false,
            "--no-posix" => posix = false,
            "--test-crash-in-delete" => test_crash_at = crate::crash::parse("delete.after-whiteout"),
            "--test-crash-at" => test_crash_at = Some(crate::crash::parse(&next(&mut i)?).ok_or(CliError::Usage)?),
            "--test-fault" => test_faults.push(crate::fault::parse(&next(&mut i)?).ok_or(CliError::Usage)?),
            "--verbose" => verbose = true,
            "--log" => {
                let f = next(&mut i)?;
                if !open_log(&f) {
                    return Err(CliError::CannotOpenLog);
                }
            }
            "-d" | "-D" => {
                let _ = next(&mut i)?;
            }
            "--stop" => return Ok(Command::Stop(num(next(&mut i)?)?)),
            _ => return Err(CliError::Usage),
        }
        i += 1;
    }
    if mounts.is_empty() || branches.is_empty() {
        return Err(CliError::Usage);
    }
    if dito == u32::MAX {
        dito = fito;
    }
    if sito == u32::MAX {
        sito = fito;
    }
    if !watch {
        cache_on = false; // without the watcher, the cache would hide direct branch changes
    }
    Ok(Command::Mount(Options {
        mounts,
        branches,
        file_info_timeout: fito,
        dir_info_timeout: dito,
        volume_info_timeout: vito,
        security_timeout: sito,
        threads,
        watch,
        purge,
        stats,
        cache_on,
        posix,
        verbose,
        test_crash_at,
        test_faults,
    }))
}

/// "\\?\C:\x\y" (or "\\?\UNC\server\share\x") without a trailing backslash
/// The `\\?\` prefix lets the branch paths grow past 260 characters.
/// @relation(REQ-CLI-01, REQ-APP-05)
pub fn full_branch_path(p: &str) -> Option<W> {
    let abs = std::path::absolute(p).ok()?;
    let mut s: W = abs.as_os_str().encode_wide_vec();
    while s.len() > 3 && s.last() == Some(&wstr::BS) {
        s.pop();
    }
    if s.len() == 3 && s[1] == wstr::COLON && s[2] == wstr::BS {
        s.pop(); // "C:\" -> "C:"
    }
    if !s.starts_with(&w("\\\\?\\")) {
        if s.starts_with(&w("\\\\")) {
            s = wstr::concat(&[&w("\\\\?\\UNC\\"), &s[2..]]);
        } else {
            s = wstr::concat(&[&w("\\\\?\\"), &s]);
        }
    }
    Some(s)
}
trait EncodeWideVec {
    fn encode_wide_vec(&self) -> W;
}
impl EncodeWideVec for std::ffi::OsStr {
    fn encode_wide_vec(&self) -> W {
        use std::os::windows::ffi::OsStrExt;
        self.encode_wide().collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Vec<String> {
        std::iter::once("winunionfs").chain(list.iter().copied()).map(String::from).collect()
    }
    fn any_dir(_: &[u16]) -> bool {
        true
    }
    fn no_log(_: &str) -> bool {
        panic!("--log was not given")
    }
    fn mount(list: &[&str]) -> Options {
        match parse(&args(list), any_dir, no_log) {
            Ok(Command::Mount(o)) => o,
            Ok(Command::Stop(_)) => panic!("expected a mount, got --stop"),
            Err(e) => panic!("expected a mount, got {e:?}"),
        }
    }
    fn error(list: &[&str]) -> CliError {
        match parse(&args(list), any_dir, |_| true) {
            Err(e) => e,
            Ok(_) => panic!("expected an error for {list:?}"),
        }
    }

    #[test]
    fn defaults() {
        let o = mount(&["-m", "T:", "--rw", "C:\\up", "--ro", "C:\\lo"]);
        assert_eq!(o.mounts, ["T:"]);
        assert_eq!(o.branches.len(), 2);
        assert!(o.branches[0].rw);
        assert!(!o.branches[1].rw);
        assert_eq!(o.branches[0].root, w("\\\\?\\C:\\up"));
        assert_eq!(
            (o.file_info_timeout, o.dir_info_timeout, o.volume_info_timeout, o.security_timeout, o.threads),
            (1000, 1000, 1000, 1000, 0)
        );
        assert_eq!((o.watch, o.purge, o.stats, o.cache_on, o.posix), (true, true, false, true, true));
        assert!(!o.verbose);
        assert_eq!(o.test_crash_at, None);
        assert!(o.test_faults.is_empty());
    }

    #[test]
    fn dir_and_security_timeouts_follow_the_file_info_timeout() {
        let o = mount(&["-m", "T:", "--ro", "C:\\lo", "--file-info-timeout", "250"]);
        assert_eq!((o.file_info_timeout, o.dir_info_timeout, o.security_timeout), (250, 250, 250));
        assert_eq!(o.volume_info_timeout, 1000);
        let o = mount(&["-m", "T:", "--ro", "C:\\lo", "--file-info-timeout", "250", "--dir-info-timeout", "7", "--security-timeout", "9"]);
        assert_eq!((o.file_info_timeout, o.dir_info_timeout, o.security_timeout), (250, 7, 9));
    }

    /// The flags; `--test-crash-in-delete` means `--test-crash-at delete.after-whiteout`.
    /// @relation(REQ-CRASH-05)
    #[test]
    fn flags() {
        let o = mount(&[
            "-m",
            "T:",
            "-m",
            "C:\\mnt",
            "--ro",
            "C:\\lo",
            "--threads",
            "4",
            "--no-purge",
            "--no-posix",
            "--stats",
            "--verbose",
            "--test-crash-in-delete",
            "-d",
            "-1",
            "-D",
            "x.log",
        ]);
        assert_eq!(o.mounts, ["T:", "C:\\mnt"]);
        assert_eq!(o.threads, 4);
        assert_eq!((o.purge, o.posix, o.stats, o.verbose), (false, false, true, true));
        assert_eq!(o.test_crash_at, Some(("delete.after-whiteout".to_string(), 1)));
        assert!(o.watch && o.cache_on);
    }

    /// The test option names a known crash point, optionally with the hit number.
    /// @relation(REQ-CRASH-05)
    #[test]
    fn crash_points() {
        let o = mount(&["-m", "T:", "--ro", "C:\\lo", "--test-crash-at", "rename.after-move"]);
        assert_eq!(o.test_crash_at, Some(("rename.after-move".to_string(), 1)));
        let o = mount(&["-m", "T:", "--ro", "C:\\lo", "--test-crash-at", "copyup.after-temp#3"]);
        assert_eq!(o.test_crash_at, Some(("copyup.after-temp".to_string(), 3)));
        assert_eq!(error(&["-m", "T:", "--ro", "C:\\lo", "--test-crash-at", "no.such.point"]), CliError::Usage);
        assert_eq!(error(&["-m", "T:", "--ro", "C:\\lo", "--test-crash-at", "rename.after-move#0"]), CliError::Usage);
        assert_eq!(error(&["-m", "T:", "--ro", "C:\\lo", "--test-crash-at"]), CliError::Usage);
    }

    /// The test option names a known fault point of the watchers; it can be given more than once.
    /// @relation(ISSUE-05, ISSUE-10)
    #[test]
    fn watcher_faults() {
        let o = mount(&["-m", "T:", "--ro", "C:\\lo", "--test-fault", "watch.read", "--test-fault", "watch.start#2+"]);
        let names: Vec<(&str, u32, bool)> = o.test_faults.iter().map(|f| (f.name, f.nth, f.repeat)).collect();
        assert_eq!(names, [("watch.read", 1, false), ("watch.start", 2, true)]);
        assert_eq!(error(&["-m", "T:", "--ro", "C:\\lo", "--test-fault", "watch.nothing"]), CliError::Usage);
        assert_eq!(error(&["-m", "T:", "--ro", "C:\\lo", "--test-fault"]), CliError::Usage);
    }

    #[test]
    fn no_watch_also_turns_the_lookup_cache_off() {
        let o = mount(&["-m", "T:", "--ro", "C:\\lo", "--no-watch"]);
        assert!(!o.watch);
        assert!(!o.cache_on);
    }

    #[test]
    fn stop_ends_the_parsing() {
        match parse(&args(&["--stop", "1234", "--bogus"]), any_dir, no_log) {
            Ok(Command::Stop(pid)) => assert_eq!(pid, 1234),
            _ => panic!("expected --stop"),
        }
    }

    #[test]
    fn log_file_goes_to_the_callback() {
        let mut seen = Vec::new();
        let r = parse(&args(&["-m", "T:", "--ro", "C:\\lo", "--log", "run.log"]), any_dir, |f| {
            seen.push(f.to_string());
            true
        });
        assert!(matches!(r, Ok(Command::Mount(_))));
        assert_eq!(seen, ["run.log"]);
        assert_eq!(parse(&args(&["--log", "x"]), any_dir, |_| false).err(), Some(CliError::CannotOpenLog));
    }

    #[test]
    fn errors() {
        assert_eq!(error(&[]), CliError::Usage);
        assert_eq!(error(&["-m", "T:"]), CliError::Usage); // no branch
        assert_eq!(error(&["--ro", "C:\\lo"]), CliError::Usage); // no mount point
        assert_eq!(error(&["-m"]), CliError::Usage); // missing value
        assert_eq!(error(&["-m", "T:", "--ro", "C:\\lo", "--threads", "many"]), CliError::Usage);
        assert_eq!(error(&["-m", "T:", "--ro", "C:\\lo", "--bogus"]), CliError::Usage);
        assert_eq!(error(&["--stop", "-1"]), CliError::Usage);
        assert_eq!(error(&["-m", "T:", "--ro", "C:\\lo", "--rw", "C:\\up"]), CliError::RwNotFirst);
        let not_dir = parse(&args(&["-m", "T:", "--ro", "C:\\missing"]), |_| false, no_log);
        assert_eq!(not_dir.err(), Some(CliError::NotADirectory("C:\\missing".into())));
    }

    #[test]
    fn branch_paths() {
        assert_eq!(full_branch_path("C:\\x\\y\\"), Some(w("\\\\?\\C:\\x\\y")));
        assert_eq!(full_branch_path("C:\\x\\y\\\\"), Some(w("\\\\?\\C:\\x\\y")));
        assert_eq!(full_branch_path("C:\\"), Some(w("\\\\?\\C:")));
        assert_eq!(full_branch_path("\\\\server\\share\\dir"), Some(w("\\\\?\\UNC\\server\\share\\dir")));
        assert_eq!(full_branch_path("\\\\?\\D:\\data"), Some(w("\\\\?\\D:\\data")));
        // a relative path is made absolute against the current directory
        let here = std::env::current_dir().unwrap();
        let expected = format!("\\\\?\\{}\\rel", here.display());
        assert_eq!(full_branch_path("rel").map(|p| wstr::s(&p)), Some(expected));
    }
}

//! The delete-intent journal: a small log file that records each delete that a program has
//! requested but WinUnionFs has not finished yet.
//!
//! Why: WinFsp runs a delete only in the Cleanup callback, when the file is closed. When the
//! file system process dies, the WinFsp driver completes a pending Cleanup without the file
//! system, so the program is told that the delete worked although nothing was done (OPEN-04).
//! The journal closes this gap: the intent is written when the delete is requested (SetDelete, or
//! an open with FILE_DELETE_ON_CLOSE), before the callback returns. The next mount finishes every
//! intent that is still open.
//!
//! The file is `upper\.unionfs\.copyup_TMP~\delete-intents.log`. It lies in the copy-up temp
//! folder on purpose: both WinUnionFs versions delete that folder when they mount, so the C++
//! version never sees the journal, and a journal can never outlive a mount of the C++ version.
//!
//! Format: UTF-8 text, one record per line, each written with one WriteFile call:
//!
//! ```text
//! I <seq> U <file-id-hex> <path>     intent: delete the upper entry with this file ID
//! I <seq> L - <path>                 intent: hide the lower entry (there is no upper entry)
//! D <seq>                            the intent <seq> is closed (done or taken back)
//! ```
//!
//! `<path>` is the union path (`\dir\name`), written as `u:` and the text, or as `x:` and the
//! UTF-16 code units in hex when the name is not valid Unicode. A later `I` line with the same
//! `<seq>` replaces the earlier one (after a copy-up or a rename of the entry). A line without
//! its final newline, or a line that does not parse, is ignored: it can only be the last line of
//! a process that was killed while it wrote it, and that intent was not acknowledged yet.
//!
//! The threat is a kill of the process, not a power loss: the journal is not flushed to the disk,
//! because a write that returned is safe in the operating system cache when only the process dies.

use std::collections::HashMap;
use std::fs::File;
use std::io;
use std::os::windows::fs::FileExt;

use crate::win::{self, W};

/// The file name of the journal inside the copy-up temp folder.
/// @relation(REQ-FMT-05)
pub const JOURNAL_FILE: &str = "delete-intents.log";

/// When no intent is open and the file is larger than this, it is cut back to 0 bytes.
const COMPACT_AT: u64 = 64 * 1024;

/// What the delete removes, so that the next mount can check that the entry did not change.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ident {
    /// The upper entry with this NTFS file ID (the lower entries of the name, if any, get a
    /// whiteout).
    Upper(u64),
    /// Only lower entries: there was no upper entry, the delete writes a whiteout.
    Lower,
}

/// One open intent, as read back at mount time.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Intent {
    pub seq: u64,
    pub ident: Ident,
    pub path: W,
}

/// The open journal of a mounted union.
pub struct Journal {
    file: File,
    len: u64,
    next_seq: u64,
    open: std::collections::HashSet<u64>,
}

impl Journal {
    /// Creates a new, empty journal (an old file is replaced).
    pub fn create(path: &[u16]) -> io::Result<Journal> {
        let file = win::create_file(
            path,
            win::GENERIC_WRITE,
            win::FILE_SHARE_READ | win::FILE_SHARE_DELETE,
            None,
            win::CREATE_ALWAYS,
            win::FILE_ATTRIBUTE_NORMAL,
        )?;
        Ok(Journal { file, len: 0, next_seq: 1, open: Default::default() })
    }

    fn append(&mut self, line: &str) -> io::Result<()> {
        let b = line.as_bytes();
        let n = self.file.seek_write(b, self.len)?;
        self.len += n as u64;
        if n != b.len() {
            return Err(io::Error::other("short write to the delete-intent journal"));
        }
        Ok(())
    }

    /// Records an intent. With `seq` = None it opens a new one and returns its number; with a
    /// number it replaces the record of that open intent (new path or new file ID).
    pub fn intent(&mut self, seq: Option<u64>, ident: Ident, path: &[u16]) -> io::Result<u64> {
        let seq = seq.unwrap_or_else(|| {
            let s = self.next_seq;
            self.next_seq += 1;
            s
        });
        let id = match ident {
            Ident::Upper(id) => format!("U {id:x}"),
            Ident::Lower => "L -".to_string(),
        };
        self.append(&format!("I {seq} {id} {}\n", encode_path(path)))?;
        self.open.insert(seq);
        Ok(seq)
    }

    /// Closes an intent (the delete is done, or it was taken back).
    pub fn done(&mut self, seq: u64) -> io::Result<()> {
        if !self.open.remove(&seq) {
            return Ok(());
        }
        self.append(&format!("D {seq}\n"))?;
        if self.open.is_empty() && self.len > COMPACT_AT {
            win::set_eof(&self.file, 0)?;
            self.len = 0;
        }
        Ok(())
    }

    /// The number of open intents.
    pub fn open_count(&self) -> usize {
        self.open.len()
    }
}

fn encode_path(p: &[u16]) -> String {
    match String::from_utf16(p) {
        Ok(s) => format!("u:{s}"),
        Err(_) => {
            let mut s = String::from("x:");
            for c in p {
                s.push_str(&format!("{c:04x}"));
            }
            s
        }
    }
}

fn decode_path(s: &str) -> Option<W> {
    if let Some(t) = s.strip_prefix("u:") {
        return Some(t.encode_utf16().collect());
    }
    let h = s.strip_prefix("x:")?;
    if h.len() % 4 != 0 {
        return None;
    }
    (0..h.len()).step_by(4).map(|i| u16::from_str_radix(&h[i..i + 4], 16).ok()).collect()
}

/// Reads the intents that are still open from the text of a journal, in the order of their
/// numbers. Broken lines and a last line without newline are ignored (see the module text).
/// @relation(REQ-CRASH-06, REQ-FMT-05)
pub fn parse_open(text: &str) -> Vec<Intent> {
    let mut open: HashMap<u64, Intent> = HashMap::new();
    let complete = match text.rfind('\n') {
        Some(i) => &text[..i + 1],
        None => "",
    };
    for line in complete.lines() {
        let mut f = line.splitn(5, ' ');
        match (f.next(), f.next().and_then(|s| s.parse::<u64>().ok())) {
            (Some("I"), Some(seq)) => {
                let ident = match (f.next(), f.next()) {
                    (Some("U"), Some(id)) => match u64::from_str_radix(id, 16) {
                        Ok(id) => Ident::Upper(id),
                        Err(_) => continue,
                    },
                    (Some("L"), Some("-")) => Ident::Lower,
                    _ => continue,
                };
                let Some(path) = f.next().and_then(decode_path) else { continue };
                if path.first() != Some(&crate::wstr::BS) {
                    continue;
                }
                open.insert(seq, Intent { seq, ident, path });
            }
            (Some("D"), Some(seq)) => {
                open.remove(&seq);
            }
            _ => {}
        }
    }
    let mut v: Vec<Intent> = open.into_values().collect();
    v.sort_by_key(|i| i.seq);
    v
}

/// Reads the open intents of the journal file at `path` (none when there is no file).
pub fn read_open(path: &[u16]) -> Vec<Intent> {
    let p = String::from_utf16_lossy(path);
    match std::fs::read(&p) {
        Ok(bytes) => parse_open(&String::from_utf8_lossy(&bytes)),
        Err(_) => Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wstr::w;

    /// The parser keeps open intents, drops closed ones, takes the last record of a number and
    /// ignores a torn last line and broken lines.
    /// @relation(REQ-CRASH-06, REQ-FMT-05)
    #[test]
    fn parse_keeps_only_open_intents() {
        let text = "I 1 U 1a2b u:\\a.txt\n\
                    I 2 L - u:\\dir\\b c.txt\n\
                    D 1\n\
                    I 3 U ff u:\\old\n\
                    I 3 U 100 u:\\new\n\
                    garbage line\n\
                    I x U 1 u:\\bad-seq\n\
                    I 4 Q 1 u:\\bad-kind\n\
                    I 5 U zz u:\\bad-id\n\
                    I 6 L - u:relative\n\
                    I 7 L - u:\\torn";
        let v = parse_open(text);
        assert_eq!(
            v,
            vec![
                Intent { seq: 2, ident: Ident::Lower, path: w("\\dir\\b c.txt") },
                Intent { seq: 3, ident: Ident::Upper(0x100), path: w("\\new") },
            ]
        );
        assert!(parse_open("").is_empty());
        assert!(parse_open("I 1 L - u:\\no-newline").is_empty());
    }

    /// Names that are not valid UTF-16 round-trip through the hex form.
    /// @relation(REQ-FMT-05)
    #[test]
    fn paths_round_trip() {
        let odd: W = vec![crate::wstr::BS, b'a' as u16, 0xD800, b'b' as u16];
        assert!(encode_path(&odd).starts_with("x:"));
        assert_eq!(decode_path(&encode_path(&odd)), Some(odd));
        let plain = w("\\Ü ß\\x.txt");
        assert_eq!(decode_path(&encode_path(&plain)), Some(plain));
        assert_eq!(decode_path("x:12"), None);
    }

    /// The file on disk: records go in order; with no open intent a large file is cut to 0 bytes.
    /// @relation(REQ-FMT-05)
    #[test]
    fn journal_file_round_trip_and_compaction() {
        let dir = std::env::temp_dir().join(format!("winunionfs-journal-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let p: W = crate::cli::full_branch_path(dir.join(JOURNAL_FILE).to_str().unwrap()).unwrap();
        let mut j = Journal::create(&p).unwrap();
        let a = j.intent(None, Ident::Upper(7), &w("\\a")).unwrap();
        let b = j.intent(None, Ident::Lower, &w("\\b")).unwrap();
        j.intent(Some(b), Ident::Lower, &w("\\b2")).unwrap();
        j.done(a).unwrap();
        assert_eq!(j.open_count(), 1);
        assert_eq!(read_open(&p), vec![Intent { seq: b, ident: Ident::Lower, path: w("\\b2") }]);
        // fill past the compaction size, then close everything
        for _ in 0..2000 {
            let s = j.intent(None, Ident::Upper(1), &w("\\some\\longer\\path\\name.txt")).unwrap();
            j.done(s).unwrap();
        }
        j.done(b).unwrap();
        assert_eq!(j.open_count(), 0);
        let len = std::fs::metadata(dir.join(JOURNAL_FILE)).unwrap().len();
        drop(j);
        let _ = std::fs::remove_dir_all(&dir);
        assert!(len < COMPACT_AT, "the journal was not cut back ({len} bytes)");
    }
}

//! The delete-intent journal: a small log file that records each delete that a program has
//! requested but WinUnionFs has not finished yet.
//!
//! Why: WinFsp runs a delete only in the Cleanup callback, when the file is closed. When the
//! file system process dies, the WinFsp driver completes a pending Cleanup without the file
//! system, so the program is told that the delete worked although nothing was done (ISSUE-04).
//! The journal closes this gap: the intent is written when the delete is requested with
//! SetDelete(true) (DeleteFile, RemoveDirectory, SetFileInformationByHandle), before the callback
//! returns. The next mount finishes every intent that is still open. The file is cut back when it
//! grows (see `COMPACT_AT`), also while intents stay open.
//!
//! A handle opened with FILE_DELETE_ON_CLOSE writes no intent, in no callback. Its delete is done
//! when the Cleanup with the delete flag has run; a kill before that leaves the file in place (the
//! old view, as on NTFS, where the name stays until the last handle closes). So the next mount
//! never deletes a file because of such an open (REQ-CRASH-04).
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
//! A <seq> U <file-id-hex> <path>     one more identity of the open intent <seq> (see below)
//! D <seq>                            the intent <seq> is closed (done or taken back)
//! ```
//!
//! `<path>` is the union path (`\dir\name`), written as `u:` and the text, or as `x:` and the
//! UTF-16 code units in hex when the name is not valid Unicode. A later `I` line with the same
//! `<seq>` replaces the earlier one and its `A` lines (after a copy-up or a rename of the entry).
//! A line without its final newline, or a line that does not parse, is ignored: it can only be
//! the last line of a process that was killed while it wrote it, and that intent was not
//! acknowledged yet.
//!
//! The `A` line (ISSUE-23): a copy-up or a rename moves the entry of a pending delete to another
//! file ID or another name. Before that move, the `A` line names the entry as it will be after
//! the move (the file ID of the copy, which a rename keeps, and the new name). So at every moment
//! one of the identities of the intent is the entry on disk, and the next mount can finish the
//! delete. After the move a new `I` line names only the new identity. An `A` line for a number
//! that is not open is ignored. A build that does not know the `A` line ignores it like any line
//! that does not parse: it then sees only the `I` line, and its identity check can only refuse
//! the delete (a lost delete, as before), never delete another entry.
//!
//! The threat is a kill of the process, not a power loss: the journal is not flushed to the disk,
//! because a write that returned is safe in the operating system cache when only the process dies.

use std::collections::HashMap;
use std::fs::File;
use std::io;
use std::os::windows::fs::FileExt;

use crate::win::{self, W};

/// The file name of the journal inside the copy-up temp folder (the folder that both versions
/// remove when they mount, so the C++ version never sees the journal).
/// @relation(REQ-FMT-05, REQ-FMT-06)
pub const JOURNAL_FILE: &str = "delete-intents.log";

/// The journal is cut back when it is larger than this and more than 4 times larger than the
/// records of the open intents: to 0 bytes when no intent is open, else to those records.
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
    /// More identities of the same entry from `A` lines (written before a copy-up or a rename
    /// moved the entry), in the order of the file. The delete may be finished for the entry
    /// that has one of the identities.
    pub also: Vec<(Ident, W)>,
}

impl Intent {
    /// All identities of the intent: the `I` line first, then the `A` lines.
    pub fn candidates(&self) -> impl Iterator<Item = (Ident, &[u16])> {
        std::iter::once((self.ident, self.path.as_slice())).chain(self.also.iter().map(|(i, p)| (*i, p.as_slice())))
    }
}

/// The open journal of a mounted union.
pub struct Journal {
    path: W,
    /// None only when a cut-back could not open the file again (every write then fails).
    file: Option<File>,
    len: u64,
    next_seq: u64,
    /// The last record of each open intent, so a cut-back can write them again.
    open: HashMap<u64, String>,
    /// The size of the records in `open`.
    live: u64,
}

/// The file is opened without FILE_SHARE_DELETE: while the union is mounted, nobody can delete
/// or rename the journal, or remove the copy-up temp folder that holds it (a journal deleted
/// from outside would take every later intent with it, unseen).
fn open_journal(path: &[u16], disposition: u32) -> io::Result<File> {
    win::create_file(path, win::GENERIC_WRITE, win::FILE_SHARE_READ, None, disposition, win::FILE_ATTRIBUTE_NORMAL)
}

impl Journal {
    /// Creates a new, empty journal (an old file is replaced).
    /// @relation(REQ-FMT-05)
    pub fn create(path: &[u16]) -> io::Result<Journal> {
        let file = open_journal(path, win::CREATE_ALWAYS)?;
        Ok(Journal { path: path.to_vec(), file: Some(file), len: 0, next_seq: 1, open: HashMap::new(), live: 0 })
    }

    fn append(&mut self, line: &str) -> io::Result<()> {
        let Some(file) = &self.file else {
            return Err(io::Error::other("the delete-intent journal is not open"));
        };
        let b = line.as_bytes();
        let n = file.seek_write(b, self.len)?;
        self.len += n as u64;
        if n != b.len() {
            return Err(io::Error::other("short write to the delete-intent journal"));
        }
        Ok(())
    }

    /// Cuts the file back when it is large and mostly closed records. With open intents, their
    /// records are written to a new file that then replaces the journal in one rename, so at
    /// every moment the file on disk holds every open intent (a kill in between leaves the old
    /// journal, and the new file is removed with the temp folder at the next mount).
    fn compact(&mut self) -> io::Result<()> {
        if self.len <= COMPACT_AT || self.len <= 4 * self.live {
            return Ok(());
        }
        if self.open.is_empty() {
            if let Some(f) = &self.file {
                win::set_eof(f, 0)?;
                self.len = 0;
            }
            return Ok(());
        }
        let mut recs: Vec<(&u64, &String)> = self.open.iter().collect();
        recs.sort();
        let text: String = recs.into_iter().map(|(_, l)| l.as_str()).collect();
        let mut tmp = self.path.clone();
        tmp.extend(".new".encode_utf16());
        {
            let f = win::create_file(&tmp, win::GENERIC_WRITE, 0, None, win::CREATE_ALWAYS, win::FILE_ATTRIBUTE_NORMAL)?;
            if f.seek_write(text.as_bytes(), 0)? != text.len() {
                return Err(io::Error::other("short write to the new delete-intent journal"));
            }
        }
        self.file = None; // the rename needs the old journal closed (no FILE_SHARE_DELETE)
        let moved = win::move_file(&tmp, &self.path, true);
        self.file = Some(open_journal(&self.path, win::OPEN_EXISTING)?);
        moved?;
        self.len = text.len() as u64;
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
        let line = format!("I {seq} {} {}\n", ident_text(ident), encode_path(path));
        self.append(&line)?;
        self.live += line.len() as u64;
        if let Some(old) = self.open.insert(seq, line) {
            self.live -= old.len() as u64;
        }
        Ok(seq)
    }

    /// Adds one more identity to the open intent `seq` (an `A` line): the entry as it will be
    /// after a copy-up or a rename that is about to move it. Does nothing for a closed number.
    /// The record is on disk when this returns, so the caller can move the entry next.
    /// @relation(REQ-FMT-05, ISSUE-23)
    pub fn also(&mut self, seq: u64, ident: Ident, path: &[u16]) -> io::Result<()> {
        if !self.open.contains_key(&seq) {
            return Ok(());
        }
        let line = format!("A {seq} {} {}\n", ident_text(ident), encode_path(path));
        self.append(&line)?;
        self.live += line.len() as u64;
        if let Some(rec) = self.open.get_mut(&seq) {
            rec.push_str(&line); // a cut-back writes the A lines again with their I line
        }
        Ok(())
    }

    /// Closes an intent (the delete is done, or it was taken back).
    /// @relation(REQ-FMT-05)
    pub fn done(&mut self, seq: u64) -> io::Result<()> {
        let Some(old) = self.open.remove(&seq) else {
            return Ok(());
        };
        self.live -= old.len() as u64;
        self.append(&format!("D {seq}\n"))?;
        self.compact()
    }

    /// The size of the file in bytes (for tests).
    pub fn file_len(&self) -> u64 {
        self.len
    }

    /// The number of open intents.
    pub fn open_count(&self) -> usize {
        self.open.len()
    }
}

fn ident_text(ident: Ident) -> String {
    match ident {
        Ident::Upper(id) => format!("U {id:x}"),
        Ident::Lower => "L -".to_string(),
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
    let h = s.strip_prefix("x:")?.as_bytes();
    // only hex digits: a damaged line can hold any text, and a cut inside a multi-byte
    // character must not panic
    if h.len() % 4 != 0 || !h.iter().all(u8::is_ascii_hexdigit) {
        return None;
    }
    h.chunks(4).map(|c| u16::from_str_radix(std::str::from_utf8(c).ok()?, 16).ok()).collect()
}

/// A path that WinFsp can send: no NUL and no other control character (below 0x20). A damaged
/// or hand-made journal can hold such a path; the repair must not act on it.
fn path_is_plausible(p: &[u16]) -> bool {
    p.first() == Some(&crate::wstr::BS) && p.iter().all(|&c| c >= 0x20)
}

/// Reads the intents that are still open from the text of a journal, in the order of their
/// numbers. Broken lines and a last line without newline are ignored (see the module text).
/// @relation(REQ-CRASH-06, REQ-FMT-05, ISSUE-23)
pub fn parse_open(text: &str) -> Vec<Intent> {
    let mut open: HashMap<u64, Intent> = HashMap::new();
    let complete = match text.rfind('\n') {
        Some(i) => &text[..i + 1],
        None => "",
    };
    for line in complete.lines() {
        let mut f = line.splitn(5, ' ');
        match (f.next(), f.next().and_then(|s| s.parse::<u64>().ok())) {
            (Some(kind @ ("I" | "A")), Some(seq)) => {
                let ident = match (f.next(), f.next()) {
                    (Some("U"), Some(id)) => match u64::from_str_radix(id, 16) {
                        Ok(id) => Ident::Upper(id),
                        Err(_) => continue,
                    },
                    (Some("L"), Some("-")) => Ident::Lower,
                    _ => continue,
                };
                let Some(path) = f.next().and_then(decode_path) else { continue };
                if !path_is_plausible(&path) {
                    continue;
                }
                if kind == "I" {
                    open.insert(seq, Intent { seq, ident, path, also: Vec::new() });
                } else if let Some(it) = open.get_mut(&seq) {
                    it.also.push((ident, path));
                }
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
mod tests;

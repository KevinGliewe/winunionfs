//! Unit tests of the journal (kept in their own file, so that the coverage number of
//! journal.rs counts only the code).

use super::*;
use crate::wstr::w;

fn it(seq: u64, ident: Ident, path: W) -> Intent {
    Intent { seq, ident, path, also: Vec::new() }
}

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
    assert_eq!(v, vec![it(2, Ident::Lower, w("\\dir\\b c.txt")), it(3, Ident::Upper(0x100), w("\\new"))]);
    assert!(parse_open("").is_empty());
    assert!(parse_open("I 1 L - u:\\no-newline").is_empty());
}

/// `A` lines (ISSUE-23): an `A` line adds an identity to the open intent with its number; it
/// is ignored for a closed or unknown number and when it does not parse; a later `I` line of
/// the number drops the `A` lines before it; the `I` line stays the first candidate.
/// @relation(REQ-FMT-05, ISSUE-23)
#[test]
fn also_lines_add_identities_to_an_open_intent() {
    let text = "A 1 U 5 u:\\before-its-intent\n\
                I 1 L - u:\\a.txt\n\
                A 1 U 1f u:\\a.txt\n\
                A 1 U 1f u:\\b.txt\n\
                A 1 Q 1 u:\\bad-kind\n\
                A 1 U 2 u:relative\n\
                I 2 U 7 u:\\c.txt\n\
                A 2 U 7 u:\\d.txt\n\
                I 2 U 7 u:\\d.txt\n\
                I 3 U 9 u:\\e.txt\n\
                D 3\n\
                A 3 U 9 u:\\f.txt\n\
                A 1 U 20 u:\\torn";
    let v = parse_open(text);
    let mut one = it(1, Ident::Lower, w("\\a.txt"));
    one.also = vec![(Ident::Upper(0x1f), w("\\a.txt")), (Ident::Upper(0x1f), w("\\b.txt"))];
    assert_eq!(v, vec![one.clone(), it(2, Ident::Upper(7), w("\\d.txt"))]);
    let c: Vec<(Ident, W)> = one.candidates().map(|(i, p)| (i, p.to_vec())).collect();
    assert_eq!(c, vec![(Ident::Lower, w("\\a.txt")), (Ident::Upper(0x1f), w("\\a.txt")), (Ident::Upper(0x1f), w("\\b.txt"))]);
}

/// The writer: `also` writes an `A` line only for an open intent, a new `I` line of the
/// number drops the `A` lines, and a cut-back of the file keeps the `A` lines of an intent
/// that stays open.
/// @relation(REQ-FMT-05, ISSUE-23)
#[test]
fn also_lines_on_disk_and_through_a_cut_back() {
    let dir = std::env::temp_dir().join(format!("winunionfs-journal-also-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let p: W = crate::cli::full_branch_path(dir.join(JOURNAL_FILE).to_str().unwrap()).unwrap();
    let mut j = Journal::create(&p).unwrap();
    let a = j.intent(None, Ident::Lower, &w("\\a.txt")).unwrap();
    j.also(a, Ident::Upper(0x42), &w("\\a.txt")).unwrap();
    j.also(a, Ident::Upper(0x42), &w("\\b.txt")).unwrap();
    let before = j.file_len();
    j.also(999, Ident::Upper(1), &w("\\never")).unwrap(); // not open: no line
    assert_eq!(j.file_len(), before, "an A line was written for a closed number");
    let b = j.intent(None, Ident::Upper(5), &w("\\x")).unwrap();
    j.also(b, Ident::Upper(5), &w("\\y")).unwrap();
    j.intent(Some(b), Ident::Upper(5), &w("\\y")).unwrap(); // the move is done: only the new identity
    let mut want_a = it(a, Ident::Lower, w("\\a.txt"));
    want_a.also = vec![(Ident::Upper(0x42), w("\\a.txt")), (Ident::Upper(0x42), w("\\b.txt"))];
    let want = vec![want_a.clone(), it(b, Ident::Upper(5), w("\\y"))];
    assert_eq!(read_open(&p), want);
    // many closed intents: the file is cut back to the records of the two open ones
    for _ in 0..3000 {
        let s = j.intent(None, Ident::Upper(1), &w("\\some\\longer\\path\\name.txt")).unwrap();
        j.done(s).unwrap();
    }
    assert!(j.file_len() < COMPACT_AT, "no cut-back happened ({} bytes)", j.file_len());
    assert_eq!(read_open(&p), want);
    j.done(a).unwrap();
    assert_eq!(read_open(&p), vec![it(b, Ident::Upper(5), w("\\y"))]);
    drop(j);
    let _ = std::fs::remove_dir_all(&dir);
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

/// A damaged journal never panics the parser and never yields a path that WinFsp cannot
/// send: non-ASCII text or an invalid UTF-8 byte after `x:`, a NUL or another control
/// character in the decoded path. Only the good line survives.
/// @relation(REQ-CRASH-06, REQ-FMT-05)
#[test]
fn damaged_lines_are_ignored_without_panic() {
    let mut bytes = Vec::new();
    bytes.extend_from_slice("I 1 L - x:abc\u{e4}bbb\n".as_bytes());
    bytes.extend_from_slice("I 2 L - x:000\u{e9}000\n".as_bytes());
    bytes.extend_from_slice(b"I 3 L - x:00\xff0041\n");
    bytes.extend_from_slice(b"I 4 L - x:005c006800690064002e0074007800740000007a\n");
    bytes.extend_from_slice("I 5 U 1 u:\\a\u{1}b\n".as_bytes());
    bytes.extend_from_slice(b"I 6 L - x:005c0061\n");
    let text = String::from_utf8_lossy(&bytes);
    let v = parse_open(&text);
    assert_eq!(v, vec![it(6, Ident::Lower, w("\\a"))]);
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
    assert_eq!(read_open(&p), vec![it(b, Ident::Lower, w("\\b2"))]);
    // close everything, then fill past the compaction size: each cut-back happens with no
    // intent open, so the file is cut to 0 bytes (the file on disk, not only the count)
    j.done(b).unwrap();
    assert_eq!(j.open_count(), 0);
    for _ in 0..2000 {
        let s = j.intent(None, Ident::Upper(1), &w("\\some\\longer\\path\\name.txt")).unwrap();
        j.done(s).unwrap();
    }
    let len = std::fs::metadata(dir.join(JOURNAL_FILE)).unwrap().len();
    assert_eq!(len, j.file_len(), "the file on disk is longer than the journal");
    drop(j);
    let _ = std::fs::remove_dir_all(&dir);
    assert!(len < COMPACT_AT, "the journal was not cut back ({len} bytes)");
}

/// One intent stays open over 20 000 other intents: the file is still cut back (it never
/// passes 2 x COMPACT_AT), and every cut-back keeps the open intent on disk. While the
/// journal is open, nobody can delete it from outside.
/// @relation(REQ-CRASH-04, REQ-FMT-05)
#[test]
fn journal_is_cut_back_while_an_intent_stays_open() {
    let dir = std::env::temp_dir().join(format!("winunionfs-journal-pin-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join(JOURNAL_FILE);
    let p: W = crate::cli::full_branch_path(file.to_str().unwrap()).unwrap();
    let mut j = Journal::create(&p).unwrap();
    let pinned = j.intent(None, Ident::Upper(0x77), &w("\\pinned.tmp")).unwrap();
    assert!(std::fs::remove_file(&file).is_err(), "the open journal could be deleted from outside");
    let mut max = 0;
    for i in 0..20_000 {
        let s = j.intent(None, Ident::Upper(1), &w("\\some\\longer\\path\\name.txt")).unwrap();
        j.done(s).unwrap();
        max = max.max(j.file_len());
        if i % 997 == 0 {
            assert_eq!(read_open(&p), vec![it(pinned, Ident::Upper(0x77), w("\\pinned.tmp"))]);
        }
    }
    assert_eq!(read_open(&p).len(), 1);
    assert_eq!(std::fs::metadata(&file).unwrap().len(), j.file_len());
    drop(j);
    let _ = std::fs::remove_dir_all(&dir);
    assert!(max <= 2 * COMPACT_AT, "the journal grew to {max} bytes");
}

/// The exact bytes that the writer puts in the file: UTF-8 text, one record per line, `I <seq> U
/// <file-id-hex> <path>`, `I <seq> L - <path>`, `A <seq> U <file-id-hex> <path>` and `D <seq>`;
/// a path as `u:` and the text (a non-ASCII name as UTF-8 bytes), or as `x:` and the UTF-16 code
/// units in hex when it is not valid Unicode. The parser reads these bytes back, and it ignores
/// a line form that it does not know (here a `Z` line, a stand-in for a form of a later build).
/// @relation(REQ-FMT-05)
#[test]
fn writer_puts_the_documented_lines_in_the_file() {
    let dir = std::env::temp_dir().join(format!("winunionfs-journal-bytes-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join(JOURNAL_FILE);
    let p: W = crate::cli::full_branch_path(file.to_str().unwrap()).unwrap();
    let odd: W = vec![crate::wstr::BS, b'a' as u16, 0xD800];
    let mut j = Journal::create(&p).unwrap();
    let a = j.intent(None, Ident::Upper(0x1a2b), &w("\\dir\\Ü x.txt")).unwrap();
    let b = j.intent(None, Ident::Lower, &w("\\low.txt")).unwrap();
    j.also(b, Ident::Upper(0xff), &w("\\moved.txt")).unwrap();
    let c = j.intent(None, Ident::Lower, &odd).unwrap();
    j.done(a).unwrap();
    drop(j);
    let want = "I 1 U 1a2b u:\\dir\\Ü x.txt\nI 2 L - u:\\low.txt\nA 2 U ff u:\\moved.txt\nI 3 L - x:005c0061d800\nD 1\n";
    assert_eq!((a, b, c), (1, 2, 3));
    let bytes = std::fs::read(&file).unwrap();
    assert_eq!(bytes, want.as_bytes(), "the file is not the documented UTF-8 text");
    // the parser reads the same bytes back; an unknown line form changes nothing
    let mut two = it(2, Ident::Lower, w("\\low.txt"));
    two.also = vec![(Ident::Upper(0xff), w("\\moved.txt"))];
    let expect = vec![two, it(3, Ident::Lower, odd)];
    assert_eq!(read_open(&p), expect);
    let mut more = String::from_utf8(bytes).unwrap();
    more.push_str("Z 2 U 77 u:\\other.txt\nZ 9\n");
    assert_eq!(parse_open(&more), expect, "a line form that the parser does not know was used");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A cut-back while intents stay open writes their records to a new file that then replaces the
/// journal in one rename: after it the journal is another file (a new file ID), no `.new` file
/// is left, and the file holds exactly the records of the open intents.
/// @relation(REQ-FMT-05)
#[test]
fn cut_back_with_open_intents_replaces_the_file_by_a_rename() {
    let dir = std::env::temp_dir().join(format!("winunionfs-journal-swap-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join(JOURNAL_FILE);
    let p: W = crate::cli::full_branch_path(file.to_str().unwrap()).unwrap();
    let mut j = Journal::create(&p).unwrap();
    let kept = j.intent(None, Ident::Upper(0x55), &w("\\kept.txt")).unwrap();
    let id_before = win::file_index(&p).unwrap();
    let mut last = j.file_len();
    let mut cut = false;
    for _ in 0..5000 {
        let s = j.intent(None, Ident::Upper(1), &w("\\some\\longer\\path\\name.txt")).unwrap();
        j.done(s).unwrap();
        if j.file_len() < last {
            cut = true;
            break;
        }
        last = j.file_len();
    }
    assert!(cut, "no cut-back happened");
    let id_after = win::file_index(&p).unwrap();
    assert_ne!(id_before, id_after, "the journal was cut back in place, not replaced by a new file");
    assert!(!dir.join(format!("{JOURNAL_FILE}.new")).exists(), "the new file was left behind");
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "I 1 U 55 u:\\kept.txt\n");
    assert_eq!(read_open(&p), vec![it(kept, Ident::Upper(0x55), w("\\kept.txt"))]);
    drop(j);
    let _ = std::fs::remove_dir_all(&dir);
}

/// Checker "issue23-code" (C6): many `A` lines on intents that stay open, `I` lines that
/// replace records with `A` lines, and many cut-backs. After each step the live count is the
/// size of the open records; after each cut-back the file is exactly the open records in
/// number order; the parsed intents equal a model; a torn `A` line at the end is ignored.
/// @relation(REQ-FMT-05, ISSUE-23)
#[test]
fn issue23_also_lines_byte_accounting_through_cut_backs() {
    let dir = std::env::temp_dir().join(format!("winunionfs-journal-acct-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join(JOURNAL_FILE);
    let p: W = crate::cli::full_branch_path(file.to_str().unwrap()).unwrap();
    let mut j = Journal::create(&p).unwrap();
    let mut model: std::collections::BTreeMap<u64, Intent> = Default::default();
    let acct = |j: &Journal| {
        let sum: u64 = j.open.values().map(|r| r.len() as u64).sum();
        assert_eq!(j.live, sum, "live bytes");
    };
    let records = |j: &Journal| -> String {
        let mut v: Vec<(&u64, &String)> = j.open.iter().collect();
        v.sort();
        v.into_iter().map(|(_, l)| l.as_str()).collect()
    };
    // five intents that stay open (numbers 1 to 5), with 0, 3, 6, 9 and 12 A lines
    for k in 0..5u64 {
        let path = w(&format!("\\keep{k}.txt"));
        let s = j.intent(None, Ident::Lower, &path).unwrap();
        let mut rec = it(s, Ident::Lower, path);
        for m in 0..3 * k {
            let p2 = w(&format!("\\keep{k}-moved{m}.txt"));
            j.also(s, Ident::Upper(0x1000 + m), &p2).unwrap();
            rec.also.push((Ident::Upper(0x1000 + m), p2));
        }
        model.insert(s, rec);
        acct(&j);
    }
    let mut cutbacks = 0;
    let mut last_len = j.file_len();
    for i in 0..6000u64 {
        let s = j.intent(None, Ident::Upper(i), &w("\\some\\longer\\path\\name.txt")).unwrap();
        j.also(s, Ident::Upper(i + 1), &w("\\some\\longer\\path\\moved.txt")).unwrap();
        if i % 3 == 0 {
            j.intent(Some(s), Ident::Upper(i + 1), &w("\\some\\longer\\path\\moved.txt")).unwrap();
        }
        acct(&j);
        if i % 500 == 250 {
            // one of the kept intents moves: an A line, sometimes then its new I line
            let k = (i / 500) % 5 + 1;
            let np = w(&format!("\\kept{k}-now{i}.txt"));
            j.also(k, Ident::Upper(0x2000 + i), &np).unwrap();
            model.get_mut(&k).unwrap().also.push((Ident::Upper(0x2000 + i), np.clone()));
            acct(&j);
            if i % 1000 == 250 {
                j.intent(Some(k), Ident::Upper(0x2000 + i), &np).unwrap();
                model.insert(k, it(k, Ident::Upper(0x2000 + i), np));
                acct(&j);
            }
        }
        j.done(s).unwrap();
        acct(&j);
        if j.file_len() < last_len {
            cutbacks += 1;
            let want = records(&j);
            assert_eq!(std::fs::read_to_string(&file).unwrap(), want, "file after cut-back {cutbacks}");
            assert_eq!(j.file_len(), want.len() as u64);
        }
        last_len = j.file_len();
        if i % 777 == 0 {
            assert_eq!(read_open(&p), model.values().cloned().collect::<Vec<_>>(), "step {i}");
        }
    }
    assert!(cutbacks >= 3, "only {cutbacks} cut-backs");
    assert_eq!(read_open(&p), model.values().cloned().collect::<Vec<_>>());
    let len = j.file_len();
    j.also(999_999, Ident::Upper(1), &w("\\x")).unwrap(); // not open: no line
    assert_eq!(j.file_len(), len);
    drop(j);
    {
        use std::io::Write;
        let mut f = std::fs::OpenOptions::new().append(true).open(&file).unwrap();
        f.write_all(b"A 1 U 99 u:\\torn").unwrap();
    }
    assert_eq!(read_open(&p), model.values().cloned().collect::<Vec<_>>(), "a torn A line was used");
    {
        use std::io::Write;
        let mut f = std::fs::OpenOptions::new().append(true).open(&file).unwrap();
        f.write_all(b"\n").unwrap();
    }
    model.get_mut(&1).unwrap().also.push((Ident::Upper(0x99), w("\\torn")));
    assert_eq!(read_open(&p), model.values().cloned().collect::<Vec<_>>(), "a complete A line was not used");
    let _ = std::fs::remove_dir_all(&dir);
}

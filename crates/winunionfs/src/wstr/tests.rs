//! Unit tests of the UTF-16 path helpers.

use super::*;

#[test]
fn utf16_round_trip() {
    let text = "\\dir\\\u{fc}n\u{ef}c\u{f6}d\u{e9}-\u{540d}\u{524d}.txt";
    assert_eq!(s(&w(text)), text);
    assert_eq!(w("ab"), [b'a' as u16, b'b' as u16]);
    assert_eq!(concat(&[&w("a"), &[BS], &w("b")]), w("a\\b"));
}

#[test]
fn case_handling() {
    assert_eq!(upper(&w("abc\u{e4}\u{f6}\u{fc}.txt")), w("ABC\u{c4}\u{d6}\u{dc}.TXT"));
    assert!(iequals(&w("CaseFile.TXT"), &w("casefile.txt")));
    assert!(iequals(&w("\u{e4}rger"), &w("\u{c4}RGER")));
    assert!(!iequals(&w("a.txt"), &w("a.txt2")));
    assert!(istarts_with(&w("\\Docs\\readme.md"), &w("\\DOCS")));
    assert!(!istarts_with(&w("\\Do"), &w("\\DOCS")));
    // ends_with is case-sensitive and needs a non-empty rest
    assert!(ends_with(&w("a.txt_HIDDEN~"), &w("_HIDDEN~")));
    assert!(!ends_with(&w("_HIDDEN~"), &w("_HIDDEN~")));
    assert!(!ends_with(&w("a.txt_hidden~"), &w("_HIDDEN~")));
}

#[test]
fn fnv_ignores_case() {
    assert_eq!(fnv(&w("\\Sub\\X.txt")), fnv(&w("\\sub\\x.TXT")));
    assert_eq!(fnv(&w("\u{e4}")), fnv(&w("\u{c4}")));
    assert_ne!(fnv(&w("a")), fnv(&w("b")));
    assert_eq!(fnv(&w("x")) >> 63, 0, "the top bit is always clear");
    assert_eq!(fnv_add(fnv_add(FNV_START, &w("ab")), &w("cd")), fnv_add(FNV_START, &w("abcd")));
}

#[test]
fn union_paths() {
    assert!(is_root(&w("\\")));
    assert!(is_root(&[]));
    assert!(!is_root(&w("\\a")));
    assert_eq!(rel(&w("\\a\\b")), w("a\\b").as_slice());
    assert!(rel(&w("\\")).is_empty());
    assert_eq!(parent(&w("\\a\\b")), w("\\a"));
    assert_eq!(parent(&w("\\a")), w("\\"));
    assert_eq!(parent(&w("\\")), w("\\"));
    assert_eq!(last_component(&w("\\a\\b.txt")), w("b.txt").as_slice());
    assert_eq!(last_component(&w("plain")), w("plain").as_slice());
    assert_eq!(child(&w("\\"), &w("x")), w("\\x"));
    assert_eq!(child(&w("\\a"), &w("x")), w("\\a\\x"));
}

#[test]
fn streams() {
    assert_eq!(split_stream(&w("\\a\\f.txt")), (w("\\a\\f.txt"), W::new()));
    assert_eq!(split_stream(&w("\\f.txt:info")), (w("\\f.txt"), w(":info")));
    assert_eq!(split_stream(&w("\\f.txt:info:$DATA")), (w("\\f.txt"), w(":info:$DATA")));
    // the unnamed data stream is the file itself, in any case
    assert_eq!(split_stream(&w("\\f.txt::$DATA")), (w("\\f.txt"), W::new()));
    assert_eq!(split_stream(&w("\\f.txt::$data")), (w("\\f.txt"), W::new()));
}

#[test]
fn meta_dir_is_recognised_in_any_case() {
    assert!(is_meta_rel(&w(".unionfs")));
    assert!(is_meta_rel(&w(".UnionFS\\a.txt_HIDDEN~")));
    assert!(!is_meta_rel(&w("")));
    assert!(!is_meta_rel(&w(".unionfs2")));
    assert!(!is_meta_rel(&w("sub\\.unionfs")));
}

#[test]
fn fast_hash_map_works() {
    let mut m: HashMap<W, u32> = HashMap::default();
    m.insert(upper(&w("abc")), 1);
    assert_eq!(m.get(&w("ABC")), Some(&1));
    let mut set: HashSet<W> = HashSet::default();
    assert!(set.insert(w("x")));
    assert!(!set.insert(w("x")));
}

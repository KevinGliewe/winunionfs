//! Unit tests of the union core that need no mount: marker names, whiteout logic, paths.

use super::*;

const UP: &str = "\\\\?\\C:\\up";
const LO: &str = "\\\\?\\D:\\lo";

fn union_of(roots: &[(&str, bool)]) -> Union {
    Union::new(roots.iter().map(|&(r, rw)| Branch { root: w(r), rw }).collect(), 1000, true)
}
fn two_branches() -> Union {
    union_of(&[(UP, true), (LO, false)])
}

#[test]
fn marker_names() {
    let u = two_branches();
    assert!(u.has_rw);
    assert_eq!(wstr::s(&u.meta_root), "\\\\?\\C:\\up\\.unionfs");
    assert_eq!(wstr::s(&u.meta_path(&w("sub\\x.txt"), HIDE_TAG)), "\\\\?\\C:\\up\\.unionfs\\sub\\x.txt_HIDDEN~");
    assert_eq!(wstr::s(&u.meta_path(&w("dir"), OPAQUE_TAG)), "\\\\?\\C:\\up\\.unionfs\\dir_OPAQUE~");
}

#[test]
fn read_only_union_has_no_meta_dir() {
    let u = union_of(&[(UP, false), (LO, false)]);
    assert!(!u.has_rw);
    assert!(u.meta_root.is_empty());
}

#[test]
fn real_paths() {
    let u = two_branches();
    assert_eq!(wstr::s(&u.real_of(0, &w("\\"))), "\\\\?\\C:\\up\\");
    assert_eq!(wstr::s(&u.real_of(1, &w("\\a\\b.txt"))), "\\\\?\\D:\\lo\\a\\b.txt");
    // the meta directory of the upper branch is not part of the union
    assert_eq!(u.union_path_from_branch(0, &w(".unionfs\\x_HIDDEN~")), None);
    assert_eq!(u.union_path_from_branch(0, &w(".UNIONFS")), None);
    assert_eq!(u.union_path_from_branch(1, &w(".unionfs")), Some(w("\\.unionfs")));
    assert_eq!(u.union_path_from_branch(0, &w("a\\b")), Some(w("\\a\\b")));
    assert_eq!(u.union_path_from_branch(0, &[]), Some(w("\\")));
}

#[test]
fn whiteouts_hide_the_name_and_everything_below() {
    let u = two_branches();
    assert!(!u.lower_hidden(&w("ANY")));
    u.wo.write().hidden.insert(w("DEL_DIR"));
    assert!(u.lower_hidden(&w("DEL_DIR")));
    assert!(u.lower_hidden(&w("DEL_DIR\\F1.TXT")));
    assert!(!u.lower_hidden(&w("DEL_DIR2")));
    assert!(!u.lower_hidden(&[]));
    assert!(u.hidden_exact(&w("DEL_DIR")));
    assert!(!u.hidden_exact(&w("DEL_DIR\\F1.TXT")));
}

#[test]
fn opaque_marker_hides_only_the_children() {
    let u = two_branches();
    u.wo.write().opaque.insert(w("SUB"));
    assert!(!u.lower_hidden(&w("SUB")), "the directory itself stays visible");
    assert!(u.lower_hidden(&w("SUB\\X.TXT")));
    assert!(u.lower_hidden(&w("SUB\\DEEP\\D1.TXT")));
    assert!(u.lower_blocked_for_children(&w("SUB")));
    assert!(!u.lower_hidden(&w("SUBX\\A")));
}

#[test]
fn whiteouts_are_kept_in_upper_case() {
    // the sets hold upper-case keys; callers look up with upper(rel)
    let u = two_branches();
    u.wo.write().hidden.insert(upper(&w("Common.txt")));
    assert!(u.lower_hidden(&upper(&w("common.TXT"))));
}

#[test]
fn whiteouts_load_from_disk() {
    let dir = std::env::temp_dir().join(format!("winunionfs-unit-{}", std::process::id()));
    let meta = dir.join(META_DIR);
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(meta.join("sub").join("deep")).unwrap();
    std::fs::create_dir_all(meta.join(TMP_DIR).join("leftover")).unwrap();
    std::fs::write(meta.join(format!("del_me.txt{HIDE_TAG}")), b"").unwrap();
    std::fs::write(meta.join("sub").join(format!("x.txt{HIDE_TAG}")), b"").unwrap();
    std::fs::write(meta.join("sub").join(format!("deep{OPAQUE_TAG}")), b"").unwrap();
    std::fs::write(meta.join("not-a-marker.txt"), b"").unwrap();
    std::fs::write(meta.join(TMP_DIR).join("leftover").join(format!("t{HIDE_TAG}")), b"").unwrap();

    let root = crate::cli::full_branch_path(dir.to_str().unwrap()).unwrap();
    let u = Union::new(vec![Branch { root, rw: true }], 1000, true);
    u.load_whiteouts();

    let wo = u.wo.read();
    let mut hidden: Vec<String> = wo.hidden.iter().map(|k| wstr::s(k)).collect();
    hidden.sort();
    let opaque: Vec<String> = wo.opaque.iter().map(|k| wstr::s(k)).collect();
    drop(wo);
    let _ = std::fs::remove_dir_all(&dir);
    assert_eq!(hidden, ["DEL_ME.TXT", "SUB\\X.TXT"]);
    assert_eq!(opaque, ["SUB\\DEEP"]);
    assert!(u.lower_hidden(&w("SUB\\DEEP\\D1.TXT")));
}

#[test]
fn copy_up_temp_dir_is_removed_at_load() {
    let dir = std::env::temp_dir().join(format!("winunionfs-unit-tmp-{}", std::process::id()));
    let tmp = dir.join(META_DIR).join(TMP_DIR);
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(tmp.join("leftover")).unwrap();
    std::fs::write(tmp.join("leftover").join("half-copied.txt"), b"x").unwrap();
    let root = crate::cli::full_branch_path(dir.to_str().unwrap()).unwrap();
    let u = Union::new(vec![Branch { root, rw: true }], 1000, true);
    u.load_whiteouts();
    // the old content is gone; the folder is made again, empty (the delete-intent journal is
    // made only at the first delete request)
    let left: Option<Vec<String>> =
        std::fs::read_dir(&tmp).ok().map(|r| r.map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect());
    drop(u);
    let _ = std::fs::remove_dir_all(&dir);
    assert_eq!(left, Some(Vec::new()), "the copy-up temp dir must be emptied at load");
}

#[test]
fn attributes() {
    assert_eq!(clean_attrs(0), win::FILE_ATTRIBUTE_NORMAL);
    assert_eq!(clean_attrs(win::FILE_ATTRIBUTE_REPARSE_POINT), win::FILE_ATTRIBUTE_NORMAL);
    assert_eq!(clean_attrs(win::FILE_ATTRIBUTE_READONLY | win::FILE_ATTRIBUTE_REPARSE_POINT), win::FILE_ATTRIBUTE_READONLY);
    let d = AttrData { attrs: 0, size: 5000, ..Default::default() };
    let fi = info_from_data(&d, 7);
    assert_eq!((fi.file_size, fi.allocation_size, fi.index_number), (5000, 8192, 7));
    let dir = AttrData { attrs: win::FILE_ATTRIBUTE_DIRECTORY, size: 5000, ..Default::default() };
    assert_eq!(info_from_data(&dir, 1).file_size, 0, "a directory reports size 0");
}

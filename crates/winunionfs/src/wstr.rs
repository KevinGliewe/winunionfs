//! UTF-16 path helpers. Union paths look like `\dir\file` (root = `\`), all as `Vec<u16>`.

use crate::win::{self, W};

pub const BS: u16 = b'\\' as u16;
pub const COLON: u16 = b':' as u16;

pub fn w(s: &str) -> W {
    s.encode_utf16().collect()
}
pub fn s(w: &[u16]) -> String {
    String::from_utf16_lossy(w)
}
pub fn upper(s: &[u16]) -> W {
    let mut u = s.to_vec();
    win::upper_in_place(&mut u);
    u
}
pub fn iequals(a: &[u16], b: &[u16]) -> bool {
    win::iequals(a, b)
}
pub fn istarts_with(s: &[u16], prefix: &[u16]) -> bool {
    s.len() >= prefix.len() && win::iequals(&s[..prefix.len()], prefix)
}
pub fn ends_with(s: &[u16], tail: &[u16]) -> bool {
    s.len() > tail.len() && &s[s.len() - tail.len()..] == tail
}
pub fn concat(parts: &[&[u16]]) -> W {
    let mut v = Vec::with_capacity(parts.iter().map(|p| p.len()).sum());
    for p in parts {
        v.extend_from_slice(p);
    }
    v
}

// FNV-1a over the upper-cased characters (index numbers, volume serial)
pub const FNV_START: u64 = 14695981039346656037;
pub fn fnv_add(mut h: u64, s: &[u16]) -> u64 {
    for &c in s {
        let c = if (b'a' as u16..=b'z' as u16).contains(&c) {
            c - 32
        } else if c > 127 {
            let mut one = [c];
            win::upper_in_place(&mut one);
            one[0]
        } else {
            c
        };
        h ^= c as u64;
        h = h.wrapping_mul(1099511628211);
    }
    h
}
pub fn fnv_finish(h: u64) -> u64 {
    h & 0x7FFF_FFFF_FFFF_FFFF
}
pub fn fnv(s: &[u16]) -> u64 {
    fnv_finish(fnv_add(FNV_START, s))
}

pub fn is_root(upath: &[u16]) -> bool {
    upath.len() <= 1
}
/// `\a\b` -> `a\b`; root -> empty
pub fn rel(upath: &[u16]) -> &[u16] {
    if upath.len() <= 1 { &[] } else { &upath[1..] }
}
pub fn parent(upath: &[u16]) -> W {
    match upath.iter().rposition(|&c| c == BS) {
        None | Some(0) => vec![BS],
        Some(i) => upath[..i].to_vec(),
    }
}
pub fn last_component(upath: &[u16]) -> &[u16] {
    match upath.iter().rposition(|&c| c == BS) {
        None => upath,
        Some(i) => &upath[i + 1..],
    }
}
pub fn child(upath: &[u16], name: &[u16]) -> W {
    if is_root(upath) { concat(&[&[BS], name]) } else { concat(&[upath, &[BS], name]) }
}
/// `\dir\file:stream[:type]` -> (`\dir\file`, `:stream[:type]`); `::$DATA` means the main stream.
pub fn split_stream(fname: &[u16]) -> (W, W) {
    match fname.iter().position(|&c| c == COLON) {
        None => (fname.to_vec(), W::new()),
        Some(i) => {
            let stream = fname[i..].to_vec();
            if iequals(&stream, &w("::$DATA")) { (fname[..i].to_vec(), W::new()) } else { (fname[..i].to_vec(), stream) }
        }
    }
}
pub fn is_meta_rel(rel: &[u16]) -> bool {
    if rel.is_empty() {
        return false;
    }
    let first = match rel.iter().position(|&c| c == BS) {
        None => rel,
        Some(i) => &rel[..i],
    };
    iequals(first, &w(crate::union::META_DIR))
}

/// FNV-1a hasher for the name sets and caches (SipHash, the std default, is slower and its
/// hash-flooding protection is not needed for local path names).
#[derive(Clone, Copy)]
pub struct Fnv64(u64);
impl Default for Fnv64 {
    fn default() -> Self {
        Fnv64(FNV_START)
    }
}
impl std::hash::Hasher for Fnv64 {
    fn finish(&self) -> u64 {
        self.0
    }
    fn write(&mut self, bytes: &[u8]) {
        let mut h = self.0;
        for &b in bytes {
            h ^= b as u64;
            h = h.wrapping_mul(1099511628211);
        }
        self.0 = h;
    }
}
pub type FastBuild = std::hash::BuildHasherDefault<Fnv64>;
pub type HashMap<K, V> = std::collections::HashMap<K, V, FastBuild>;
pub type HashSet<K> = std::collections::HashSet<K, FastBuild>;

#[cfg(test)]
mod tests;

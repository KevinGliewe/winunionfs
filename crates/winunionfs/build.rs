// WinFsp may only be delay-loaded (the DLL is found at run time through the registry, see
// winfsp::winfsp_init). Link arguments from a dependency's build script are not passed on to
// the final binary, so the binary crate emits them itself. This is what
// winfsp::build::winfsp_link_delayload() does, without compiling the whole winfsp crate a second
// time as a build dependency.
/// @relation(REQ-SYS-02)
fn main() {
    println!("cargo:rustc-link-lib=dylib=delayimp");
    println!("cargo:rustc-link-arg=/DELAYLOAD:winfsp-x64.dll");
    println!("cargo:rerun-if-changed=build.rs");
}

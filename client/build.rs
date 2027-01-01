//! Includes the modules' files, and links WinFsp's DLL on Windows.

use std::path::{Path, PathBuf};

/// Writes `module_files.rs`, which has each file in `modules/<name>/`. `<system>.sets` is the
/// step and the gap for `read` and `write` with `<system>.bin`. The tests
/// of modules also have the files in the directory that OR_DM_TEST_MODULES has.
fn module_files() {
    println!("cargo:rustc-check-cfg=cfg(or_dm_test_modules)");
    println!("cargo:rerun-if-env-changed=OR_DM_TEST_MODULES");
    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let mut dirs = vec![manifest.join("modules")];
    if let Some(test) = std::env::var_os("OR_DM_TEST_MODULES") {
        dirs.push(manifest.join(test));
        println!("cargo:rustc-cfg=or_dm_test_modules");
    }
    let mut files = String::from("/// Each module file: its module, its system and its bytes.\npub static FILES: &[(&str, &str, &[u8])] = &[\n");
    let mut sets = String::from("/// How far apart the sectors of a set are, for each file that has them.\npub static SETS: &[(&str, &str, Spacings)] = &[\n");
    let entries = |dir: &Path| {
        let mut e: Vec<PathBuf> = std::fs::read_dir(dir).into_iter().flatten().map(|e| e.unwrap().path()).collect();
        e.sort();
        e
    };
    for dir in &dirs {
        println!("cargo:rerun-if-changed={}", dir.display());
        for module in entries(dir).iter().filter(|p| p.is_dir()) {
            println!("cargo:rerun-if-changed={}", module.display());
            for file in entries(module).iter().filter(|p| p.extension().is_some_and(|e| e == "bin")) {
                println!("cargo:rerun-if-changed={}", file.display());
                let name = module.file_name().unwrap().to_string_lossy();
                let system = file.file_stem().unwrap().to_string_lossy();
                files.push_str(&format!("    ({name:?}, {system:?}, include_bytes!({:?})),\n", file.display()));
                let spacings = file.with_extension("sets");
                println!("cargo:rerun-if-changed={}", spacings.display());
                if let Ok(text) = std::fs::read_to_string(&spacings) {
                    let of = |access: &str| {
                        let line = text.lines().find_map(|l| l.strip_prefix(access)).unwrap();
                        let n: Vec<u32> = line.split_whitespace().map(|n| n.parse().unwrap()).collect();
                        format!("Spacing {{ step: {}, gap: {} }}", n[0], n[1])
                    };
                    sets.push_str(&format!("    ({name:?}, {system:?}, Spacings {{ read: {}, write: {} }}),\n", of("read"), of("write")));
                }
            }
        }
    }
    files.push_str("];\n");
    sets.push_str("];\n");
    files.push_str(&sets);
    let out = PathBuf::from(std::env::var("OUT_DIR").unwrap()).join("module_files.rs");
    std::fs::write(out, files).unwrap();
}

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    module_files();
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    let arch = match std::env::var("CARGO_CFG_TARGET_ARCH").as_deref() {
        Ok("x86_64") => "x64",
        Ok("aarch64") => "a64",
        _ => panic!("WinFsp is supported on x86_64 and aarch64"),
    };

    // winfsp_wrs_sys picks its import library by the build machine's
    // architecture, so a cross build requires the target's as well.
    println!("cargo:rustc-link-lib=dylib=winfsp-{arch}");

    // WinFsp's bin directory isn't on PATH. The DLL is delay loaded, and
    // winfsp_wrs::init() loads it from the install directory before a mount.
    println!("cargo:rustc-link-lib=dylib=delayimp");
    println!("cargo:rustc-link-arg-bins=/DELAYLOAD:winfsp-{arch}.dll");
    // The unit test build of the bin doesn't call WinFsp, so the linker warns
    // that the delay load is unused (LNK4199).
    println!("cargo:rustc-link-arg-bins=/IGNORE:4199");
}

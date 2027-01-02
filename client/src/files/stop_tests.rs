//! Changes to a ProDOS disk that stop half way.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::Arc;

use super::*;
use super::damage_tests::{dir, run, volume_of};
use crate::backend::{Backend, FileBackend};
use crate::disk::Disk;
use crate::fs::ffs::tests::bytes;
use crate::stops::after_each_write;

/// Every file and directory by its path, with a file's contents. Fails for one that can't
/// be read.
fn tree(path: &Path, case: &str) -> BTreeMap<String, Option<Vec<u8>>> {
    let disk = Arc::new(Disk::new(Box::new(FileBackend::open(path).unwrap())));
    let mut s = Session::open(disk).unwrap_or_else(|e| panic!("{case}: {e}"));
    let mut out = BTreeMap::new();
    let mut dirs: Vec<Vec<String>> = vec![Vec::new()];
    while let Some(dir) = dirs.pop() {
        let names: Vec<&str> = dir.iter().map(String::as_str).collect();
        let fs = s.fs(0).unwrap();
        for e in fs.list(&names).unwrap_or_else(|e| panic!("{case}: {names:?}: {e}")) {
            let file = [&names[..], &[&e.name]].concat();
            let contents = (e.kind != Kind::Dir).then(|| {
                let mut out = Vec::new();
                fs.read(&file, &mut out).unwrap_or_else(|e| panic!("{case}: {file:?}: {e}"));
                out
            });
            assert!(out.insert(file.join("/"), contents).is_none(), "{case}: {file:?} is there twice");
            if e.kind == Kind::Dir {
                dirs.push(file.iter().map(|n| n.to_string()).collect());
            }
        }
    }
    out
}

/// Runs `line` on the image. At every place it can stop, each file and directory is as it was
/// before or as it is after, and no file that it keeps is gone.
fn stops(path: &Path, line: &str) {
    let before = tree(path, line);
    let image = std::fs::read(path).unwrap();
    let backend = || Box::new(FileBackend::open(path).unwrap()) as Box<dyn Backend>;
    run(&Arc::new(Disk::new(backend())), line).unwrap_or_else(|e| panic!("{line}: {e}"));
    let after = tree(path, line);
    assert_ne!(before, after, "{line}");
    std::fs::write(path, image).unwrap();
    let contents = |t: &BTreeMap<String, Option<Vec<u8>>>| t.values().flatten().cloned().collect::<BTreeSet<_>>();
    let keeps: BTreeSet<_> = contents(&before).intersection(&contents(&after)).cloned().collect();
    let change = |b| run(&Arc::new(Disk::new(b)), line).unwrap();
    after_each_write(path, backend, change, |done| {
        let case = format!("{line}, after {done} sectors");
        let now = tree(path, &case);
        for entry in &now {
            let known = before.get(entry.0) == Some(entry.1) || after.get(entry.0) == Some(entry.1);
            assert!(known, "{case}: {} is damaged", entry.0);
        }
        for (name, data) in &before {
            assert!(after.get(name) != Some(data) || now.get(name) == Some(data), "{case}: {name} is gone");
        }
        assert!(keeps.is_subset(&contents(&now)), "{case}: a file is gone");
    });
}

/// The seventh entry of a directory block is in both of the block's sectors on a 5.25 inch
/// disk. Each command that changes a directory is stopped while it writes one.
#[test]
fn a_change_to_a_prodos_directory_that_stops_damages_nothing() {
    let root = dir("stops");
    let image = root.join("disk.dsk");
    let words = ["or-dm", "format", "--yes", "--fs", "prodos", "--image", image.to_str().unwrap()];
    crate::tests::run_format(&words).unwrap();
    let disk = Arc::new(Disk::new(Box::new(FileBackend::open(&image).unwrap())));
    let v = volume_of(&disk).unwrap();
    let pc = |name: &str, size: usize, seed: u32| {
        let file = root.join(name);
        std::fs::write(&file, bytes(size, seed)).unwrap();
        file.display().to_string()
    };
    // F06 and D/G06 are the seventh entries.
    for n in 1..=12 {
        run(&disk, &format!("put\t{}\t{v}F{n:02}", pc("pc.txt", 600, n))).unwrap();
    }
    run(&disk, &format!("mkdir\t{v}D")).unwrap();
    for n in 1..=12 {
        run(&disk, &format!("put\t{}\t{v}D/G{n:02}", pc("pc.txt", 100, 100 + n))).unwrap();
    }
    drop(disk);
    let full = std::fs::read(&image).unwrap();
    // The same with the seventh entry of each empty.
    let disk = Arc::new(Disk::new(Box::new(FileBackend::open(&image).unwrap())));
    run(&disk, &format!("rm\t--yes\t{v}F06")).unwrap();
    run(&disk, &format!("rm\t--yes\t{v}D/G06")).unwrap();
    drop(disk);
    let room = std::fs::read(&image).unwrap();
    // The same with no free block below 256, so that a new file's block numbers are two bytes.
    std::fs::write(&image, &full).unwrap();
    let disk = Arc::new(Disk::new(Box::new(FileBackend::open(&image).unwrap())));
    run(&disk, &format!("put\t{}\t{v}BIG", pc("big.txt", 100_000, 50))).unwrap();
    drop(disk);
    let high = std::fs::read(&image).unwrap();

    let replacement = pc("new.txt", 3000, 60);
    let one = pc("one.txt", 100, 61);
    for (disk, lines) in [
        (&full, vec![
            format!("rm\t--yes\t{v}F06"),
            format!("rm\t--yes\t{v}D/G06"),
            format!("mv\t{v}F06\t{v}OTHER.NAME"),
            format!("mv\t{v}F06\t{v}D/F06"),
            format!("mv\t{v}D/G06\t{v}G06"),
            format!("mv\t--yes\t{v}F01\t{v}F06"),
            format!("put\t--yes\t{replacement}\t{v}F06"),
            format!("put\t--yes\t{one}\t{v}D/G06"),
            format!("cp\t--yes\t{v}F01\t{v}F06"),
        ]),
        (&room, vec![
            format!("put\t{one}\t{v}NEW"),
            format!("put\t{replacement}\t{v}D/NEW"),
            format!("mkdir\t{v}NEW"),
            format!("mkdir\t{v}D/NEW"),
            format!("cp\t{v}F01\t{v}NEW"),
            format!("mv\t{v}D/G01\t{v}NEW"),
            format!("mv\t{v}F07\t{v}D/NEW"),
            format!("mv\t{v}D\t{v}E"),
        ]),
        (&high, vec![format!("put\t--yes\t{replacement}\t{v}F06"), format!("put\t--yes\t{one}\t{v}F06")]),
    ] {
        for line in lines {
            std::fs::write(&image, disk).unwrap();
            stops(&image, &line);
        }
    }
}

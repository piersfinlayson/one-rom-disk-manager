//! Apple II files on real disks. `APPLE_DISKS` is a directory of disk images, and nothing
//! in it is changed.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use super::*;
use crate::backend::FileBackend;
use crate::files::{FileCommand, Session};
use crate::fs::{self, Entry, Filesystem, Kind};
use clap::Parser;

fn images(dir: &Path, found: &mut Vec<PathBuf>) {
    let mut entries: Vec<_> = std::fs::read_dir(dir).unwrap().map(|e| e.unwrap().path()).collect();
    entries.sort();
    for p in entries {
        let extension = p.extension().map(|e| e.to_string_lossy().to_lowercase());
        if p.is_dir() {
            images(&p, found);
        } else if matches!(extension.as_deref(), Some("dsk" | "do" | "po" | "hdv" | "d13")) {
            found.push(p);
        }
    }
}

fn open(path: &Path) -> Option<(Dos, Box<dyn Filesystem>)> {
    let disk = Arc::new(Disk::new(Box::new(FileBackend::open(path).ok()?)));
    let dos = dos_of(&disk).ok()??;
    let dev = Device::new(disk.clone(), 0, disk.size(), disk.sector_size(), 0);
    Some((dos, match dos {
        Dos::Dos33 | Dos::Dos32 => Box::new(dos33::open(dev, 254).unwrap()),
        Dos::ProDos => Box::new(prodos::open(dev).ok()?),
    }))
}

/// The sectors or blocks that a disk's files, directories and map use, from the free ones
/// the map has. A disk whose map isn't right before a test can't be used to check the
/// test.
fn used(path: &Path) -> u64 {
    let (dos, mut fs) = open(path).unwrap();
    let total = match dos {
        Dos::Dos33 => 560,
        Dos::Dos32 => 455,
        Dos::ProDos => std::fs::metadata(path).unwrap().len() / 512,
    };
    total - fs.free_blocks().unwrap()
}

type Each<'a> = dyn FnMut(&mut dyn Filesystem, &[&str], &Entry) + 'a;

fn walk(fs: &mut dyn Filesystem, dir: &[&str], each: &mut Each) -> io::Result<()> {
    for e in fs.list(dir)? {
        let path = [dir, &[e.name.as_str()]].concat();
        each(fs, &path, &e);
        if e.kind == Kind::Dir {
            walk(fs, &path, each)?;
        }
    }
    Ok(())
}

#[derive(Parser)]
struct Line {
    #[command(subcommand)]
    command: FileCommand,
}

fn run(image: &Path, line: &[&str]) -> Result<(), String> {
    let disk = Arc::new(Disk::new(Box::new(FileBackend::open(image)?)));
    Session::open(disk)?.run(&Line::try_parse_from([&["or-dm"], line].concat()).unwrap().command)
}

/// Every file is read, and each is the same after `get` and `put` to an empty disk.
#[test]
#[ignore = "needs APPLE_DISKS"]
fn every_file_on_real_disks() {
    let dir = std::env::var("APPLE_DISKS").expect("APPLE_DISKS is a directory of disk images");
    let mut paths = Vec::new();
    images(Path::new(&dir), &mut paths);
    let work = Path::new(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp/apple-disks");
    let mut counts: BTreeMap<String, usize> = BTreeMap::new();
    let mut add = |what: String| *counts.entry(what).or_default() += 1;
    for path in paths {
        let Some((dos, mut fs)) = open(&path) else {
            add("not DOS 3.3 or ProDOS".into());
            continue;
        };
        add(format!("{} disks", dos.name()));
        if let Err(e) = fs.listing(&[], fs::Only::All, "", Default::default()) {
            add(format!("catalog: {e}"));
            continue;
        }
        let mut files = Vec::new();
        let r = walk(&mut *fs, &[], &mut |fs, p, e| {
            if e.kind == Kind::File {
                let mut data = Vec::new();
                let r = fs.read(p, &mut data);
                files.push((p.iter().map(|s| s.to_string()).collect::<Vec<_>>(), e.clone(), r.map(|()| data)));
            }
        });
        if let Err(e) = r {
            add(format!("list: {e}"));
            continue;
        }
        let _ = std::fs::remove_dir_all(&work);
        std::fs::create_dir_all(&work).unwrap();
        for (p, e, data) in files.iter().filter(|(p, ..)| p.len() == 1) {
            let data = match data {
                Ok(d) => d,
                Err(e) => {
                    add(format!("read: {e}"));
                    continue;
                }
            };
            add("files read".into());
            let fs::Attributes::Apple(a) = &e.attributes else { unreachable!() };
            let shown = if dos.is_dos3() { dos33::display(&p[0]) } else { p[0].clone() };
            let to = crate::fs::apple::pc::pc_file(&work, e, a, &shown);
            let bytes = if to.single { crate::fs::apple::pc::single(&e.name, a, data) } else { data.clone() };
            std::fs::write(&to.path, bytes).unwrap();
            add(if to.single { "AppleSingle files".into() } else { "files with a PC name".into() });
            let name = to.path.file_name().unwrap().to_string_lossy().into_owned();
            match crate::fs::apple::pc::incoming(&to.path, &name, None, None) {
                Ok(new) => {
                    let back = match &new.name {
                        crate::fs::apple::pc::Name::Pc(n) if dos.is_dos3() => dos33::new_name(n).ok(),
                        crate::fs::apple::pc::Name::Pc(n) => prodos::new_name(n).ok(),
                        crate::fs::apple::pc::Name::Disk(n) if dos.is_dos3() => Some(dos33::from_other(n)),
                        crate::fs::apple::pc::Name::Disk(n) => Some(n.clone()),
                    };
                    let usual = a.file_type == SYSTEM && a.aux == 0;
                    let same = back.as_ref() == Some(&e.name) && new.file_type == a.file_type && (new.aux == a.aux || usual) && new.contents == *data;
                    add(if same { "the same after get and put".into() } else { format!("not the same: type {}", type_name(a.file_type)) });
                    if !same && std::env::var("SHOW").is_ok() {
                        println!("{}: {shown:?} {a:?} {:?} {}", path.display(), back, new.contents == *data);
                    }
                }
                Err(e) => add(format!("put: {}", e.rsplit(": ").next().unwrap())),
            }
        }
    }
    for (what, n) in counts {
        println!("{n:7}  {what}");
    }
}

/// Copies files to and from a disk many times, and then deletes them. The map has the same
/// free sectors as before.
#[test]
#[ignore = "needs APPLE_DISKS"]
fn the_map_is_right_after_many_changes() {
    let dir = std::env::var("APPLE_DISKS").expect("APPLE_DISKS is a directory of disk images");
    let mut paths = Vec::new();
    images(Path::new(&dir), &mut paths);
    let work = Path::new(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp");
    const SIZES: [usize; 6] = [0, 1, 511, 512, 513, 3000];
    let mut tried = BTreeMap::new();
    for path in paths {
        let Some((dos, mut fs)) = open(&path) else { continue };
        let free = fs.free_blocks().unwrap_or(0);
        let n = tried.entry(dos.name()).or_insert(0);
        if !(10..500).contains(&free) || *n % 1000 == 40 {
            continue;
        }
        *n += 1;
        let copy = work.join(format!("apple-map.{}", path.extension().unwrap().to_string_lossy().to_lowercase()));
        std::fs::copy(&path, &copy).unwrap();
        let before = used(&copy);
        // A `put` that fails because the disk or directory is full has to leave the map
        // as it was.
        let mut refused = 0;
        for round in 0..3usize {
            for (i, size) in SIZES.into_iter().enumerate() {
                let pc = work.join(format!("ZQ{i}_0x2000.bin"));
                std::fs::write(&pc, vec![(round + i) as u8 + 1; size]).unwrap();
                match run(&copy, &["put", "--yes", pc.to_str().unwrap(), "S6D1:"]) {
                    Ok(()) => {
                        let got = work.join("zq.bin");
                        run(&copy, &["get", "--yes", &format!("S6D1:ZQ{i}"), got.to_str().unwrap()]).unwrap();
                        assert_eq!(std::fs::read(&got).unwrap(), vec![(round + i) as u8 + 1; size], "{}", path.display());
                    }
                    Err(e) if e.ends_with(" is full") => refused += 1,
                    Err(e) => panic!("{}: {e}", path.display()),
                }
            }
        }
        let moved = run(&copy, &["mv", "--yes", "S6D1:ZQ1", "S6D1:ZQ2"]);
        assert!(moved.is_ok() || refused > 0, "{moved:?}");
        for i in 0..SIZES.len() {
            match run(&copy, &["rm", &format!("S6D1:ZQ{i}")]) {
                Err(e) if !e.ends_with(": not found") => panic!("{}: {e}", path.display()),
                _ => {}
            }
        }
        *n += (refused > 0) as usize * 1000;
        assert_eq!(used(&copy), before, "{}", path.display());
    }
    println!("disks tried, with 1000 for each that was filled: {tried:?}");
}

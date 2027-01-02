//! `rm` of a file with a link to a sector that isn't on the disk and of a looped directory,
//! and `mv` and `put` in a looped directory.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use super::*;
use super::damage_tests::{dir, run, volume_of};
use crate::backend::FileBackend;
use crate::disk::Disk;
use crate::fs::Device;
use crate::fs::ffs::tests::{bytes, colliding};
use crate::layout::commodore::named;

/// An image that `format` made, with a directory for the PC's files.
struct Image {
    root: PathBuf,
    path: PathBuf,
    /// What a path on it starts with.
    v: String,
}

impl Image {
    fn new(name: &str, extension: &str, fs: Option<&str>, size: Option<u64>) -> Self {
        let root = dir(name);
        let path = root.join(format!("{name}.{extension}"));
        if let Some(size) = size {
            std::fs::File::create(&path).unwrap().set_len(size).unwrap();
        }
        let mut words = vec!["or-dm", "format", "--yes", "--image", path.to_str().unwrap()];
        words.extend(fs.map(|fs| ["--fs", fs]).into_iter().flatten());
        crate::tests::run_format(&words).unwrap();
        let v = volume_of(&open(&path)).unwrap();
        Self { root, path, v }
    }

    /// Runs `line`, whose paths on the disk start with `@`.
    fn run(&self, line: &str) -> Result<(), String> {
        run(&open(&self.path), &line.replace('@', &self.v))
    }

    fn put(&self, name: &str, size: usize) {
        let file = self.root.join(format!("{}.txt", name.replace('/', "-")));
        std::fs::write(&file, bytes(size, size as u32)).unwrap();
        self.run(&format!("put\t{}\t@{name}", file.display())).unwrap();
    }

    fn get(&self, name: &str) -> Vec<u8> {
        let to = self.root.join("got");
        let _ = std::fs::remove_file(&to);
        self.run(&format!("get\t@{name}\t{}", to.display())).unwrap();
        std::fs::read(&to).unwrap()
    }

    fn free(&self) -> u64 {
        let mut s = Session::open(open(&self.path)).unwrap();
        s.fs(0).unwrap().free_blocks().unwrap()
    }

    fn patch(&self, change: impl FnOnce(&mut [u8])) {
        let mut data = std::fs::read(&self.path).unwrap();
        change(&mut data);
        std::fs::write(&self.path, data).unwrap();
    }
}

fn open(path: &Path) -> Arc<Disk> {
    Arc::new(Disk::new(Box::new(FileBackend::open(path).unwrap())))
}

/// Where `bytes` is first in an image.
fn at(data: &[u8], bytes: &[u8]) -> usize {
    data.windows(bytes.len()).position(|w| w == bytes).expect("it's there")
}

/// Where a Commodore disk's entry for the file `name` is, from its type.
fn cbm_entry(data: &[u8], name: &str) -> usize {
    let mut field = [0xA0; 16];
    field[..name.len()].copy_from_slice(name.as_bytes());
    at(data, &field) - 3
}

/// Where a track and sector are in a Commodore image.
fn sector(drive: &str, track: u8, sector: u8) -> usize {
    (named(drive).track(track.into()).unwrap().first as usize + sector as usize) * 256
}

/// `rm` deletes `BAD`, and `put` replaces one like it. `GOOD` is as it was. `frees` is whether
/// `BAD` has blocks that can be found.
fn deleted_and_replaced(image: &Image, frees: bool, damage: impl Fn(&Image)) {
    image.put("GOOD", 3000);
    let good = image.get("GOOD");
    for replace in [false, true] {
        image.put("BAD", 2000);
        damage(image);
        let free = image.free();
        if replace {
            image.put("BAD", 1000);
            assert_eq!(image.get("BAD"), bytes(1000, 1000));
        }
        image.run("rm\t--yes\t@BAD").unwrap();
        match frees {
            true => assert!(image.free() > free, "{}", image.path.display()),
            false => assert_eq!(image.free(), free, "{}", image.path.display()),
        }
        assert!(image.run("type\t@BAD").unwrap_err().ends_with("not found"));
        assert_eq!(image.get("GOOD"), good, "{}", image.path.display());
    }
}

#[test]
fn deletes_a_cbm_file_with_a_link_off_the_disk() {
    for (name, extension, drive) in [("rm-1541", "d64", "1541"), ("rm-1581", "d81", "1581")] {
        let image = Image::new(name, extension, None, None);
        // The link of its second sector, then of its entry.
        deleted_and_replaced(&image, true, |image| {
            image.patch(|d| {
                let e = cbm_entry(d, "BAD");
                let first = sector(drive, d[e + 1], d[e + 2]);
                let second = sector(drive, d[first], d[first + 1]);
                d[second..second + 2].copy_from_slice(&[200, 3]);
            })
        });
        deleted_and_replaced(&image, false, |image| {
            image.patch(|d| {
                let e = cbm_entry(d, "BAD");
                d[e + 1..e + 3].copy_from_slice(&[200, 3]);
            })
        });
    }
}

#[test]
fn deletes_a_dos_33_file_with_a_link_off_the_disk() {
    let image = Image::new("rm-dos33", "dsk", Some("dos33"), None);
    // The catalog's first sector is the last of track 17. An entry is 35 bytes, and `GOOD`
    // has the first.
    let entry = |n: usize| (17 * 16 + 15) * 256 + 0x0B + n * 35;
    let list = |d: &[u8], n: usize| (d[entry(n)] as usize * 16 + d[entry(n) + 1] as usize) * 256;
    // Its second sector is one past the disk, and its third is `GOOD`'s.
    deleted_and_replaced(&image, true, |image| {
        image.patch(|d| {
            // An entry of a deleted file starts with 0xFF, and `put` uses it again.
            let (good, bad) = (list(d, 0), list(d, 1));
            let shared: [u8; 2] = d[good + 0x0C..good + 0x0E].try_into().unwrap();
            d[bad + 0x0E..bad + 0x10].copy_from_slice(&[99, 0]);
            d[bad + 0x10..bad + 0x12].copy_from_slice(&shared);
        })
    });
}

#[test]
fn deletes_a_prodos_file_with_a_link_off_the_disk() {
    let image = Image::new("rm-prodos", "hdv", Some("prodos"), Some(1 << 20));
    // A sapling's key is its index, which has the low bytes and then the high ones.
    let index = |d: &[u8], name: &str| {
        let entry = at(d, &[&[0x20 | name.len() as u8], name.as_bytes()].concat());
        u16::from_le_bytes([d[entry + 0x11], d[entry + 0x12]]) as usize * 512
    };
    deleted_and_replaced(&image, true, |image| {
        image.patch(|d| {
            let (good, bad) = (index(d, "GOOD"), index(d, "BAD"));
            (d[bad + 1], d[bad + 257]) = (0xFF, 0xFF);
            (d[bad + 2], d[bad + 258]) = (d[good], d[good + 256]);
        })
    });
}

#[test]
fn deletes_an_amiga_file_with_a_link_off_the_disk() {
    let image = Image::new("rm-ffs", "adf", None, Some(901_120));
    for extension in [false, true] {
        deleted_and_replaced(&image, true, |image| {
            let disk = open(&image.path);
            let mut fs = crate::fs::ffs::Ffs::open(Device::new(disk.clone(), 0, disk.size(), 512, 2)).unwrap();
            crate::fs::ffs::tests::link_off_the_disk(&mut fs, "BAD", "GOOD", extension);
        });
    }
}

/// `rm` deletes the files in the looped directory `D`, and then it.
fn emptied_and_deleted(image: &Image, names: &[&str], free: u64) {
    let shown = format!("{}D", image.v);
    assert!(image.run("ls\t@D").unwrap_err().contains("damaged"), "{shown}");
    assert_eq!(image.run("rm\t--yes\t@D").unwrap_err(), format!("{shown}: directory not empty"));
    for (n, name) in names.iter().enumerate() {
        image.run(&format!("rm\t--yes\t@D/{name}")).unwrap_or_else(|e| panic!("{names:?}: {e}"));
        let gone = image.run(&format!("rm\t--yes\t@D/{name}")).unwrap_err();
        assert!(gone.ends_with("not found"), "{n} of {names:?}: {gone}");
    }
    image.run("rm\t--yes\t@D").unwrap_or_else(|e| panic!("{names:?}: {e}"));
    assert_eq!(image.free(), free, "{shown}");
}

#[test]
fn deletes_a_looped_1581_directory() {
    let image = Image::new("rm-partition", "d81", None, None);
    let free = image.free();
    for names in [&[][..], &["A", "B"]] {
        image.run("mkdir\t--blocks\t120\t@D").unwrap();
        for name in names {
            image.put(&format!("D/{name}"), 600);
        }
        // The directory's first sector is sector 3 of the partition's first track.
        image.patch(|d| {
            let e = cbm_entry(d, "D");
            let first = sector("1581", d[e + 1], 3);
            let track = d[e + 1];
            d[first..first + 2].copy_from_slice(&[track, 3]);
        });
        match names.is_empty() {
            true => image.run("rm\t--yes\t@D").unwrap(),
            false => emptied_and_deleted(&image, names, free),
        }
        assert_eq!(image.free(), free);
    }
}

#[test]
fn deletes_a_looped_prodos_directory() {
    let image = Image::new("rm-subdirectory", "hdv", Some("prodos"), Some(1 << 20));
    let free = image.free();
    for names in [&[][..], &["A", "B"]] {
        image.run("mkdir\t@D").unwrap();
        for name in names {
            image.put(&format!("D/{name}"), 600);
        }
        // Its first block is linked to itself.
        image.patch(|d| {
            let entry = at(d, &[0xD1, b'D']);
            let key = [d[entry + 0x11], d[entry + 0x12]];
            let block = u16::from_le_bytes(key) as usize * 512;
            d[block + 2..block + 4].copy_from_slice(&key);
        });
        match names.is_empty() {
            true => image.run("rm\t--yes\t@D").unwrap(),
            false => emptied_and_deleted(&image, names, free),
        }
        assert_eq!(image.free(), free);
    }
}

#[test]
fn deletes_the_files_in_a_looped_amiga_directory() {
    let image = Image::new("rm-drawer", "adf", None, Some(901_120));
    let free = image.free();
    let names = colliding(false, 3);
    // Each is deleted first, in the middle and last.
    for order in [[0, 1, 2], [2, 1, 0], [1, 2, 0]] {
        image.run("mkdir\t@D").unwrap();
        for name in &names {
            image.put(&format!("D/{name}"), 600);
        }
        let disk = open(&image.path);
        let mut fs = crate::fs::ffs::Ffs::open(Device::new(disk.clone(), 0, disk.size(), 512, 2)).unwrap();
        // The last in the chain is linked to the first.
        crate::fs::ffs::tests::loop_chain(&mut fs, &["D", &names[2]], &["D", &names[0]]);
        let names = order.map(|n| names[n].as_str());
        emptied_and_deleted(&image, &names, free);
    }
}

#[test]
fn deletes_the_files_in_a_looped_root_directory() {
    // The directory's first sector, where its link is, and the files that fill it.
    let cbm = ("rm-root", "d64", None, sector("1541", 18, 1), [18, 1], 0, 8);
    let dos33 = ("rm-catalog", "dsk", Some("dos33"), (17 * 16 + 15) * 256, [17, 15], 1, 7);
    for (name, extension, fs, sector, link, at, count) in [cbm, dos33] {
        let image = Image::new(name, extension, fs, None);
        let free = image.free();
        let names: Vec<String> = (0..count).map(|n| format!("F{n}")).collect();
        names.iter().for_each(|n| image.put(n, 600));
        image.patch(|d| d[sector + at..sector + at + 2].copy_from_slice(&link));
        for name in names.iter().rev() {
            image.run(&format!("rm\t--yes\t@{name}")).unwrap_or_else(|e| panic!("{extension}: {e}"));
        }
        assert_eq!(image.free(), free, "{extension}");
    }
}

/// A file that leaves a looped chain, or is replaced in one, leaves the others in it.
#[test]
fn moves_and_replaces_in_a_looped_amiga_directory() {
    let image = Image::new("mv-drawer", "adf", None, Some(901_120));
    let names = colliding(false, 3);
    // The first, middle and last of the chain.
    for (which, name) in names.iter().enumerate() {
        let others: Vec<&String> = names.iter().filter(|&n| n != name).collect();
        for change in ["out", "to another chain", "replaced"] {
            let case = format!("{which} {change}");
            let dir = format!("D{which}{}", &change[..1]);
            image.run(&format!("mkdir\t@{dir}")).unwrap();
            for n in &names {
                image.put(&format!("{dir}/{n}"), 600);
            }
            let disk = open(&image.path);
            let mut fs = crate::fs::ffs::Ffs::open(Device::new(disk.clone(), 0, disk.size(), 512, 2)).unwrap();
            // The last in the chain is linked to the first.
            crate::fs::ffs::tests::loop_chain(&mut fs, &[&dir, &names[2]], &[&dir, &names[0]]);
            let mut there: Vec<(String, usize)> = others.iter().map(|n| (format!("{dir}/{n}"), 600)).collect();
            match change {
                "out" => {
                    image.run(&format!("mv\t@{dir}/{name}\t@moved{which}")).unwrap();
                    there.push((format!("moved{which}"), 600));
                }
                "to another chain" => {
                    image.run(&format!("mv\t@{dir}/{name}\t@{dir}/other")).unwrap();
                    there.push((format!("{dir}/other"), 600));
                }
                _ => {
                    image.put(&format!("{dir}/{name}"), 900);
                    there.push((format!("{dir}/{name}"), 900));
                }
            }
            image.run(&format!("ls\t@{dir}")).unwrap_or_else(|e| panic!("{case}: {e}"));
            let disk = open(&image.path);
            let mut fs = crate::fs::ffs::Ffs::open(Device::new(disk.clone(), 0, disk.size(), 512, 2)).unwrap();
            let mut listed: Vec<String> = fs.list(&[&dir]).unwrap().into_iter().map(|e| e.name).collect();
            let mut want: Vec<String> = there.iter().filter_map(|(p, _)| p.strip_prefix(&format!("{dir}/"))).map(String::from).collect();
            listed.sort();
            want.sort();
            assert_eq!(listed, want, "{case}");
            for (path, size) in there {
                assert_eq!(image.get(&path), bytes(size, size as u32), "{case}: {path}");
            }
        }
    }
}

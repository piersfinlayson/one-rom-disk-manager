//! Tests on image files formatted by `format`. Every change is checked by
//! `check`, which decodes the volume without the code under test.

use std::collections::{BTreeMap, HashSet};
use std::io::{self, Read};
use std::path::PathBuf;
use std::sync::Arc;

use super::*;

use crate::backend::{Backend, Ended, read_at, write_at};
use crate::disk::Disk;
use crate::fs::{DateStamp, Device, Filesystem, Kind};
use crate::layout::amiga::SECTOR_SIZE;
use crate::stops::after_each_write;
use super::rdb::Rdb;

const DATE: DateStamp = DateStamp {
    days: 17_000,
    minutes: 61,
    ticks: 7,
};

/// A new file's attributes with that date.
fn dated() -> fs::Attributes {
    fs::Attributes::Amiga(Attributes::new(DATE))
}

/// An image of `mib` MiB formatted as `dos`, `DOS\0` to `DOS\3`. An empty
/// volume's blocks are the same for all four apart from the DOS type.
pub(crate) fn image(name: &str, mib: u64, dos: u8) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp");
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join(name);
    let f = std::fs::File::create(&path).unwrap();
    f.set_len(mib << 20).unwrap();
    drop(f);
    let mut b = unsynced(&path);
    let (geo, mut part) = super::hard_disk::plan(b.sector_count(), false).unwrap();
    part.dos_type = 0x444F_5300 | dos as u32;
    super::hard_disk::write(b.as_mut(), &geo, &part, b"Test", DATE, &mut |_, _| {}).unwrap();
    path
}

/// The image file without `FileBackend`'s sync after every write, which
/// makes thousands of small writes slow.
struct Unsynced {
    file: std::fs::File,
    sectors: u64,
    ended: Arc<Ended>,
}

impl Backend for Unsynced {
    fn source(&self) -> String {
        "unsynced".into()
    }

    fn sector_size(&self) -> usize {
        SECTOR_SIZE
    }

    fn sector_count(&self) -> u64 {
        self.sectors
    }

    fn max_sectors(&self) -> u32 {
        2048
    }

    fn read(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()> {
        read_at(&self.file, buf, lba * SECTOR_SIZE as u64)
    }

    fn write(&mut self, lba: u64, buf: &[u8]) -> io::Result<()> {
        write_at(&self.file, buf, lba * SECTOR_SIZE as u64)
    }

    fn ended(&self) -> Arc<Ended> {
        self.ended.clone()
    }
}

pub(crate) fn unsynced(path: &PathBuf) -> Box<dyn Backend> {
    let file = std::fs::OpenOptions::new().read(true).write(true).open(path).unwrap();
    let sectors = file.metadata().unwrap().len() / SECTOR_SIZE as u64;
    Box::new(Unsynced {
        file,
        sectors,
        ended: Arc::default(),
    })
}

pub(crate) fn open(path: &PathBuf) -> Ffs {
    open_on(unsynced(path))
}

fn open_on(backend: Box<dyn Backend>) -> Ffs {
    let disk = Arc::new(Disk::new(backend));
    let rdb = Rdb::read(&disk).unwrap().unwrap();
    let p = &rdb.partitions[0];
    let dev = Device::new(disk.clone(), p.first_byte(), p.bytes(), p.block_size() as usize, p.reserved);
    Ffs::open(dev).unwrap()
}

/// Deterministic bytes for file contents.
pub(crate) fn bytes(n: usize, seed: u32) -> Vec<u8> {
    let mut x = seed.wrapping_mul(2_654_435_761).wrapping_add(1);
    (0..n)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            x as u8
        })
        .collect()
}

fn create(fs: &mut Ffs, path: &str, data: &[u8]) {
    let p: Vec<&str> = path.split('/').collect();
    fs.create(&p, data.len() as u64, &mut &data[..], &dated()).unwrap();
}

fn read(fs: &mut Ffs, path: &str) -> Vec<u8> {
    let p: Vec<&str> = path.split('/').collect();
    let mut out = Vec::new();
    fs.read(&p, &mut out).unwrap();
    out
}

fn be(b: &[u8], long: usize) -> u32 {
    u32::from_be_bytes(b[long * 4..long * 4 + 4].try_into().unwrap())
}

fn sums_to_zero(b: &[u8]) -> bool {
    (0..128).fold(0u32, |s, i| s.wrapping_add(be(b, i))) == 0
}

fn upper(c: u8, intl: bool) -> u8 {
    if c.is_ascii_lowercase() || (intl && (0xE0..=0xFE).contains(&c) && c != 0xF7) {
        c - 32
    } else {
        c
    }
}

fn hash(name: &[u8], intl: bool) -> usize {
    let mut h = name.len() as u32;
    for &c in name {
        h = (h * 13 + upper(c, intl) as u32) & 0x7FF;
    }
    h as usize % 72
}

/// Decodes the entire volume from the image file and returns every file's
/// contents by path. Fails on anything that would make AmigaDOS validate the
/// volume.
pub(crate) fn check(path: &PathBuf) -> BTreeMap<String, Vec<u8>> {
    let img = std::fs::read(path).unwrap();
    let block = |n: u64| &img[n as usize * 512..n as usize * 512 + 512];
    let rdsk = block(0);
    // An ADF has no RDB and its volume starts at block 0.
    let (first, blocks) = if &rdsk[..4] == b"RDSK" {
        let part = block(be(rdsk, 7) as u64);
        let cyl = be(part, 35) as u64 * be(part, 37) as u64;
        let first = be(part, 41) as u64 * cyl;
        (first, (be(part, 42) as u64 - be(part, 41) as u64 + 1) * cyl)
    } else {
        (0, img.len() as u64 / 512)
    };
    let b = |n: u32| block(first + n as u64);
    let dos = b(0)[3];
    let (ofs, intl) = (dos & 1 == 0, dos & 2 != 0);
    let root = ((2 + blocks - 1) / 2) as u32;
    let r = b(root);
    assert!(sums_to_zero(r) && be(r, 0) == 2 && be(r, 127) == 1, "root block");
    assert_eq!(be(r, 78), u32::MAX, "bitmap flag");

    let mut used: HashSet<u32> = HashSet::from([root]);
    let mut bitmaps: Vec<u32> = (79..104).map(|i| be(r, i)).take_while(|&x| x != 0).collect();
    let mut ext = be(r, 104);
    while ext != 0 {
        used.insert(ext);
        let e = b(ext);
        bitmaps.extend((0..127).map(|i| be(e, i)).take_while(|&x| x != 0));
        ext = be(e, 127);
    }
    used.extend(&bitmaps);

    let mut files = BTreeMap::new();
    let mut dirs = vec![(root, String::new())];
    while let Some((dir, prefix)) = dirs.pop() {
        let d = b(dir);
        for slot in 0..72 {
            let mut n = be(d, 6 + slot);
            let mut last = 0;
            while n != 0 {
                assert!(n > last, "hash chain in ascending order");
                last = n;
                let h = b(n);
                assert!(sums_to_zero(h) && be(h, 0) == 2 && be(h, 1) == n, "header {n}");
                assert_eq!(be(h, 125), dir, "parent of {n}");
                let name = &h[433..433 + h[432] as usize];
                assert_eq!(hash(name, intl), slot, "hash slot of {n}");
                assert!(used.insert(n), "block {n} used twice");
                let path = format!("{prefix}{}", String::from_utf8_lossy(name));
                match be(h, 127) as i32 {
                    2 => dirs.push((n, format!("{path}/"))),
                    -3 => {
                        let size = be(h, 81) as usize;
                        let mut data = Vec::new();
                        let mut table = h;
                        let mut blocks_of = Vec::new();
                        loop {
                            for i in 0..be(table, 2) as usize {
                                blocks_of.push(be(table, 77 - i));
                            }
                            let next = be(table, 126);
                            if next == 0 {
                                break;
                            }
                            table = b(next);
                            assert!(sums_to_zero(table) && be(table, 0) == 16 && be(table, 1) == next);
                            assert_eq!(be(table, 125), n, "extension block's file");
                            assert!(used.insert(next), "block {next} used twice");
                        }
                        let per = if ofs { 488 } else { 512 };
                        assert_eq!(blocks_of.len(), size.div_ceil(per), "data blocks of {path}");
                        assert_eq!(be(h, 4), blocks_of.first().copied().unwrap_or(0));
                        for (i, &db) in blocks_of.iter().enumerate() {
                            assert!(used.insert(db), "block {db} used twice");
                            let blk = b(db);
                            if ofs {
                                assert!(sums_to_zero(blk) && be(blk, 0) == 8, "OFS data block {db}");
                                assert_eq!(be(blk, 1), n);
                                assert_eq!(be(blk, 2), i as u32 + 1);
                                assert_eq!(be(blk, 4), blocks_of.get(i + 1).copied().unwrap_or(0));
                                data.extend_from_slice(&blk[24..24 + be(blk, 3) as usize]);
                            } else {
                                data.extend_from_slice(blk);
                            }
                        }
                        data.truncate(size);
                        assert_eq!(data.len(), size);
                        files.insert(path, data);
                    }
                    t => panic!("unexpected type {t} at {n}"),
                }
                n = be(h, 124);
            }
        }
    }
    for n in 2..blocks as u32 {
        let i = n as usize - 2;
        let bm = b(bitmaps[i / 4064]);
        let free = be(bm, 1 + i % 4064 / 32) & (1 << (i % 32)) != 0;
        assert_eq!(free, !used.contains(&n), "bitmap bit for block {n}");
    }
    for &bm in &bitmaps {
        assert!(sums_to_zero(b(bm)), "bitmap block {bm}");
    }
    files
}

/// Each DOS type gets its own image so tests can run in parallel.
fn each_type(name: &str, mut test: impl FnMut(PathBuf, bool, bool)) {
    for dos in 0..4u8 {
        let path = image(&format!("{name}-dos{dos}.hdf"), 16, dos);
        test(path, dos & 1 == 0, dos & 2 != 0);
    }
}

#[test]
fn files_of_every_size_read_back() {
    each_type("sizes", |path, ofs, _| {
        let mut fs = open(&path);
        let per = if ofs { 488 } else { 512 };
        // Sizes around one block, one header's table and one extension
        // block's table.
        let sizes = [0, 1, per - 1, per, per + 1, 72 * per, 72 * per + 1, 144 * per + 1, 300_000];
        let mut want = BTreeMap::new();
        for (i, &n) in sizes.iter().enumerate() {
            let data = bytes(n, i as u32);
            create(&mut fs, &format!("f{i}"), &data);
            want.insert(format!("f{i}"), data);
        }
        for (name, data) in &want {
            assert_eq!(&read(&mut fs, name), data);
        }
        assert_eq!(check(&path), want);
        let e = fs.stat(&["f8"]).unwrap();
        assert_eq!((e.kind, e.size, e.attributes), (Kind::File, 300_000, dated()));
    });
}

#[test]
fn hash_collisions_and_long_chains() {
    each_type("chains", |path, _, intl| {
        let mut fs = open(&path);
        let mut want = BTreeMap::new();
        fs.mkdir(&["Dir"], &dated()).unwrap();
        // 400 names chain 5 or 6 deep in 72 slots.
        for i in 0..400 {
            let name = format!("Dir/entry{i:03}");
            let data = bytes(i % 7 * 100, i as u32);
            create(&mut fs, &name, &data);
            want.insert(name, data);
        }
        let colliding: Vec<_> = (0..400)
            .filter(|i| hash(format!("entry{i:03}").as_bytes(), intl) == hash(b"entry000", intl))
            .collect();
        assert!(colliding.len() > 3);
        assert_eq!(fs.list(&["Dir"]).unwrap().len(), 400);
        assert_eq!(check(&path), want);
        // Delete from the middle and both ends of a chain.
        for &i in [colliding[0], colliding[colliding.len() / 2], *colliding.last().unwrap()].iter() {
            let name = format!("entry{i:03}");
            fs.delete(&["Dir", &name]).unwrap();
            want.remove(&format!("Dir/{name}"));
            assert_eq!(check(&path), want);
        }
        for (name, data) in &want {
            assert_eq!(&read(&mut fs, name), data);
        }
    });
}

/// The file that is replaced can be next to the one that is moved in their hash chain.
#[test]
fn a_file_renamed_to_another_in_its_hash_chain() {
    each_type("chain-rename", |path, _, intl| {
        let blank = std::fs::read(&path).unwrap();
        let names: Vec<String> = (0..).map(|i| format!("entry{i:03}")).filter(|n| hash(n.as_bytes(), intl) == 5).take(4).collect();
        for (from, to) in (0..4).flat_map(|a| (0..4).map(move |b| (a, b))).filter(|(a, b)| a != b) {
            std::fs::write(&path, &blank).unwrap();
            let mut fs = open(&path);
            let mut want = BTreeMap::new();
            for (n, name) in names.iter().enumerate() {
                create(&mut fs, name, &bytes(3000, n as u32));
                want.insert(name.clone(), bytes(3000, n as u32));
            }
            fs.rename(&[&names[from]], &[&names[to]]).unwrap();
            let moved = want.remove(&names[from]).unwrap();
            want.insert(names[to].clone(), moved);
            assert_eq!(check(&path), want, "{from} to {to}");
        }
    });
}

#[test]
fn names_compare_by_the_volume_s_rule() {
    each_type("names", |path, _, intl| {
        let mut fs = open(&path);
        create(&mut fs, "ÄBC", b"1");
        assert!(fs.stat(&["äbc"]).is_ok() == intl);
        assert!(fs.stat(&["äBC"]).is_ok() == intl);
        assert!(fs.stat(&["ÄbC"]).is_ok());
        create(&mut fs, "Mixed", b"2");
        assert_eq!(read(&mut fs, "MIXED"), b"2");
        assert_eq!(fs.stat(&["mixed"]).unwrap().name, "Mixed");
        check(&path);
    });
}

#[test]
fn replace_delete_and_rename() {
    each_type("change", |path, _, _| {
        let mut fs = open(&path);
        let initial = fs.free_blocks().unwrap();
        fs.mkdir(&["A"], &dated()).unwrap();
        fs.mkdir(&["A", "B"], &dated()).unwrap();
        create(&mut fs, "A/B/f", &bytes(50_000, 1));
        create(&mut fs, "A/B/f", &bytes(3_000, 2));
        let mut want = BTreeMap::from([("A/B/f".to_string(), bytes(3_000, 2))]);
        assert_eq!(check(&path), want);

        fs.rename(&["A", "B", "f"], &["g"]).unwrap();
        want = BTreeMap::from([("g".to_string(), bytes(3_000, 2))]);
        assert_eq!(check(&path), want);
        fs.rename(&["g"], &["G"]).unwrap();
        assert_eq!(fs.stat(&["g"]).unwrap().name, "G");

        create(&mut fs, "A/h", &bytes(10, 3));
        fs.rename(&["A", "h"], &["G"]).unwrap();
        want = BTreeMap::from([("G".to_string(), bytes(10, 3))]);
        assert_eq!(check(&path), want);

        fs.rename(&["A"], &["A", "B", "C"]).unwrap_err();
        fs.rename(&["A", "B"], &["C"]).unwrap();
        assert_eq!(fs.list(&["C"]).unwrap().len(), 0);
        fs.delete(&["A"]).unwrap();
        let e = fs.mkdir(&["C", "D"], &dated()).and_then(|_| fs.delete(&["C"])).unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::DirectoryNotEmpty);
        fs.delete(&["C", "D"]).unwrap();
        fs.delete(&["C"]).unwrap();
        fs.delete(&["G"]).unwrap();
        assert!(check(&path).is_empty());
        assert_eq!(fs.free_blocks().unwrap(), initial);
        assert_eq!(open(&path).free_blocks().unwrap(), initial);
        assert!(fs.list(&[]).unwrap().is_empty());
    });
}

#[test]
fn free_blocks_come_back() {
    let path = image("free.hdf", 16, 3);
    let mut fs = open(&path);
    let before = fs.free_blocks().unwrap();
    create(&mut fs, "f", &bytes(100_000, 1));
    // 196 data blocks, the header and 2 extension blocks.
    assert_eq!(fs.free_blocks().unwrap(), before - 199);
    fs.delete(&["f"]).unwrap();
    assert_eq!(fs.free_blocks().unwrap(), before);
}

#[test]
fn bad_names_and_paths_fail() {
    let path = image("bad.hdf", 16, 3);
    let mut fs = open(&path);
    let long = "x".repeat(31);
    let e = fs.create(&[&long], 0, &mut io::empty(), &dated()).unwrap_err();
    assert_eq!(e.kind(), io::ErrorKind::InvalidInput);
    assert_eq!(e.to_string(), "names can be a maximum of 30 characters");
    create(&mut fs, &"y".repeat(30), b"ok");
    assert_eq!(fs.mkdir(&["a:b"], &dated()).unwrap_err().kind(), io::ErrorKind::InvalidInput);
    assert_eq!(fs.stat(&["nope"]).unwrap_err().kind(), io::ErrorKind::NotFound);
    create(&mut fs, "file", b"x");
    assert_eq!(fs.list(&["file"]).unwrap_err().kind(), io::ErrorKind::NotADirectory);
    assert_eq!(fs.mkdir(&["file"], &dated()).unwrap_err().kind(), io::ErrorKind::AlreadyExists);
    fs.mkdir(&["dir"], &dated()).unwrap();
    let e = fs.create(&["dir"], 0, &mut io::empty(), &dated()).unwrap_err();
    assert_eq!(e.kind(), io::ErrorKind::IsADirectory);
    check(&path);
}

/// A reader that fails part way through, as a PC read error does.
struct Failing(usize);

impl Read for Failing {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.0 == 0 {
            return Err(io::Error::other("read failed"));
        }
        let n = buf.len().min(self.0);
        buf[..n].fill(0x55);
        self.0 -= n;
        Ok(n)
    }
}

#[test]
fn failed_write_leaves_the_volume_unchanged() {
    let path = image("fail.hdf", 16, 1);
    let mut fs = open(&path);
    create(&mut fs, "keep", b"old");
    let free = fs.free_blocks().unwrap();
    let e = fs.create(&["new"], 200_000, &mut Failing(100_000), &dated()).unwrap_err();
    assert_eq!(e.to_string(), "read failed");
    fs.create(&["keep"], 200_000, &mut Failing(0), &dated()).unwrap_err();
    assert_eq!(check(&path), BTreeMap::from([("keep".to_string(), b"old".to_vec())]));
    assert_eq!(open(&path).free_blocks().unwrap(), free);
    create(&mut fs, "new", b"fine");
    assert_eq!(read(&mut fs, "new"), b"fine");
}

#[test]
fn full_volume_fails_without_writing() {
    let path = image("full.hdf", 1, 3);
    let mut fs = open(&path);
    let free = fs.free_blocks().unwrap();
    let e = fs.create(&["big"], free * 512, &mut io::repeat(1), &dated()).unwrap_err();
    assert_eq!(e.kind(), io::ErrorKind::StorageFull);
    assert!(check(&path).is_empty());
    let needs = |n: u64| 1 + n + n.saturating_sub(72).div_ceil(72);
    let n = (0..free).rev().find(|&n| needs(n) <= free).unwrap();
    fs.create(&["big"], n * 512, &mut io::repeat(1), &dated()).unwrap();
    assert_eq!(fs.free_blocks().unwrap(), free - needs(n));
    check(&path);
}

#[test]
fn unvalidated_volume_is_read_only() {
    let path = image("invalid.hdf", 16, 3);
    create(&mut open(&path), "f", b"data");
    // Clear the root's bitmap flag as AmigaDOS leaves it after a crash.
    let fs = open(&path);
    let mut r = fs.header(fs.root).unwrap();
    fs.set_back(&mut r, BM_FLAG, 0);
    fs.write_header(fs.root, &mut r).unwrap();
    let mut fs = open(&path);
    assert_eq!(read(&mut fs, "f"), b"data");
    let e = fs.mkdir(&["d"], &dated()).unwrap_err();
    assert_eq!(e.kind(), io::ErrorKind::ReadOnlyFilesystem);
}

#[test]
#[should_panic(expected = "bitmap bit")]
fn check_finds_a_wrong_bitmap_bit() {
    let path = image("checked.hdf", 16, 3);
    let mut fs = open(&path);
    create(&mut fs, "f", b"data");
    let root = fs.root;
    fs.set_free(root, true).unwrap();
    fs.flush_bitmap().unwrap();
    check(&path);
}

#[cfg(all(test, unix))]
/// Sets the date of an entry on a floppy disk's image as AmigaDOS `SetDate` does.
pub(crate) fn set_date(path: &PathBuf, name: &[&str], date: DateStamp) {
    let disk = Arc::new(Disk::new(unsynced(path)));
    let size = disk.size();
    let fs = Ffs::open(Device::new(disk, 0, size, SECTOR_SIZE, 2)).unwrap();
    let (_, n) = fs.resolve(name).unwrap();
    let mut b = fs.header(n).unwrap();
    fs.set_date(&mut b, super::DATE, date);
    fs.write_header(n, &mut b).unwrap();
}

#[cfg(all(test, unix))]
/// Sets an entry's protection bits as AmigaDOS `Protect` does.
pub(crate) fn protect(path: &PathBuf, entry: &[&str], bits: u32) {
    let fs = open(path);
    let (_, n) = fs.resolve(entry).unwrap();
    let mut b = fs.header(n).unwrap();
    fs.set_back(&mut b, PROTECT, bits);
    fs.write_header(n, &mut b).unwrap();
}

/// Adds a link of `kind` called `name` to the root, as `or-dm` can't make one. A hard
/// link is to `to`, and a soft link has `to` in it.
pub(crate) fn link(fs: &mut Ffs, name: &str, kind: i32, to: &str) {
    let n = fs.allocate(1).unwrap()[0];
    let target = (kind != ST_SOFTLINK).then(|| fs.resolve(&[to]).unwrap().1);
    let mut b = fs.new_header(n, fs.root, name.as_bytes(), kind, &Attributes::new(DATE));
    match target {
        Some(t) => {
            let mut h = fs.header(t).unwrap();
            fs.set_back(&mut b, REAL_ENTRY, t);
            fs.set_back(&mut b, NEXT_LINK, fs.back(&h, NEXT_LINK));
            fs.set_back(&mut h, NEXT_LINK, n);
            fs.write_header(t, &mut h).unwrap();
        }
        None => b[24..24 + to.len()].copy_from_slice(to.as_bytes()),
    }
    let (at, next) = fs.chain_position(fs.root, name.as_bytes(), n).unwrap();
    fs.set_back(&mut b, HASH_CHAIN, next);
    fs.write_header(n, &mut b).unwrap();
    fs.point(at, n, DATE).unwrap();
    fs.flush_bitmap().unwrap();
}

#[test]
fn a_file_with_hard_links_passes_to_the_first_of_them() {
    let path = image("hard.hdf", 16, 3);
    let mut fs = open(&path);
    let before = fs.free_blocks().unwrap();
    create(&mut fs, "a", b"one");
    link(&mut fs, "b", ST_LINKFILE, "a");
    link(&mut fs, "c", ST_LINKFILE, "a");
    // A write through either name is seen through every one, as in AmigaDOS.
    create(&mut fs, "b", b"two");
    assert_eq!(read(&mut fs, "a"), b"two");
    create(&mut fs, "a", &bytes(2000, 1));
    assert_eq!(read(&mut fs, "c"), bytes(2000, 1));
    // The newest link is first.
    fs.delete(&["a"]).unwrap();
    assert_eq!(fs.stat(&["c"]).unwrap().kind, Kind::File);
    assert_eq!(fs.stat(&["b"]).unwrap().kind, Kind::HardLink { dir: false });
    assert_eq!(read(&mut fs, "b"), bytes(2000, 1));
    fs.delete(&["b"]).unwrap();
    assert_eq!(read(&mut fs, "c"), bytes(2000, 1));
    fs.delete(&["c"]).unwrap();
    assert_eq!(fs.free_blocks().unwrap(), before);
}

#[test]
fn rename_moves_and_replaces_links() {
    let path = image("linkmove.hdf", 16, 3);
    let mut fs = open(&path);
    let before = fs.free_blocks().unwrap();
    create(&mut fs, "a", b"one");
    create(&mut fs, "n", b"new");
    link(&mut fs, "b", ST_LINKFILE, "a");
    let e = fs.rename(&["b"], &["a"]).unwrap_err();
    assert_eq!(e.to_string(), "source and destination are the same");
    fs.rename(&["b"], &["b2"]).unwrap();
    // Replacing a file with links passes its contents to one of them.
    fs.rename(&["n"], &["a"]).unwrap();
    assert_eq!(read(&mut fs, "a"), b"new");
    assert_eq!(read(&mut fs, "b2"), b"one");
    link(&mut fs, "s", ST_SOFTLINK, "a");
    fs.rename(&["b2"], &["s"]).unwrap();
    assert_eq!(read(&mut fs, "s"), b"one");
    fs.delete(&["s"]).unwrap();
    fs.delete(&["a"]).unwrap();
    assert_eq!(fs.free_blocks().unwrap(), before);
}

#[test]
fn soft_links_are_followed_on_the_volume() {
    let path = image("soft.hdf", 16, 3);
    let mut fs = open(&path);
    fs.mkdir(&["d"], &dated()).unwrap();
    create(&mut fs, "d/f", b"f");
    for (name, to) in [("root", ":d/f"), ("volume", "test:d/f"), ("relative", "d/f"), ("up", "d//d/f"), ("dir", "d")] {
        link(&mut fs, name, ST_SOFTLINK, to);
    }
    for name in ["root", "volume", "relative", "up"] {
        assert_eq!(fs.follow(&[name]).unwrap().unwrap(), ["d", "f"], "{name}");
    }
    assert_eq!(fs.follow(&["d", "f"]).unwrap(), None);
    // A soft link to a directory is followed in a path.
    assert_eq!(read(&mut fs, "dir/f"), b"f");
    for (name, to) in [("away", "Work:f"), ("nothing", "g"), ("loop", "loop"), ("above", "/f")] {
        link(&mut fs, name, ST_SOFTLINK, to);
        assert_eq!(fs.follow(&[name]).unwrap_err().to_string(), format!("is a soft link to {to}"));
    }
    // Replacing and deleting a soft link leave what it leads to.
    create(&mut fs, "relative", b"own");
    assert_eq!(fs.stat(&["relative"]).unwrap().kind, Kind::File);
    fs.delete(&["root"]).unwrap();
    assert_eq!(read(&mut fs, "d/f"), b"f");
}

/// Makes the directory `path` contain itself, under its own name.
pub(crate) fn contain(fs: &mut Ffs, path: &[&str]) {
    let (_, n) = fs.resolve(path).unwrap();
    let mut b = fs.header(n).unwrap();
    let slot = fs.slot_long(fs.hash(path.last().unwrap().as_bytes()));
    put(&mut b, slot, n);
    fs.write_header(n, &mut b).unwrap();
}

/// Links the header of `last` to that of `first` in their hash chain.
pub(crate) fn loop_chain(fs: &mut Ffs, last: &[&str], first: &[&str]) {
    let ((_, n), (_, to)) = (fs.resolve(last).unwrap(), fs.resolve(first).unwrap());
    let mut b = fs.header(n).unwrap();
    fs.set_back(&mut b, HASH_CHAIN, to);
    fs.write_header(n, &mut b).unwrap();
}

/// Makes the file `bad` have a block that isn't on the disk and a block of `good`'s, or an
/// extension block that isn't on the disk.
pub(crate) fn link_off_the_disk(fs: &mut Ffs, bad: &str, good: &str, extension: bool) {
    let ((_, n), (_, other)) = (fs.resolve(&[bad]).unwrap(), fs.resolve(&[good]).unwrap());
    let first = get(&fs.header(other).unwrap(), fs.at(51));
    let mut b = fs.header(n).unwrap();
    match extension {
        true => fs.set_back(&mut b, EXTENSION, 0x00FF_FFFF),
        false => {
            put(&mut b, fs.at(51) - 1, 0x00FF_FFFF);
            put(&mut b, fs.at(51) - 2, first);
        }
    }
    fs.write_header(n, &mut b).unwrap();
}

/// Puts the number of the block after a file's header in `name`'s first extension block.
fn extend(fs: &mut Ffs, name: &str, to: u32) {
    let (_, n) = fs.resolve(&[name]).unwrap();
    let e = fs.back(&fs.header(n).unwrap(), EXTENSION);
    let mut b = fs.header(e).unwrap();
    fs.set_back(&mut b, EXTENSION, to);
    fs.write_header(e, &mut b).unwrap();
}

fn extension(fs: &mut Ffs, name: &str) -> u32 {
    let (_, n) = fs.resolve(&[name]).unwrap();
    fs.back(&fs.header(n).unwrap(), EXTENSION)
}

/// `loop`'s extension blocks loop, and `into`'s run into them. A block is freed only when the
/// last file that has it is deleted.
#[test]
fn deletes_files_that_loop() {
    each_type("loops", |path, _, _| {
        let mut fs = open(&path);
        let empty = fs.free_blocks().unwrap();
        // 100 data blocks each, a header and an extension block.
        let size = 100 * fs.data_size();
        create(&mut fs, "loop", &bytes(size, 1));
        create(&mut fs, "into", &bytes(size, 2));
        create(&mut fs, "good", &bytes(size, 3));
        let free = fs.free_blocks().unwrap();
        assert_eq!(empty - free, 306);
        let looped = extension(&mut fs, "loop");
        extend(&mut fs, "loop", looped);
        extend(&mut fs, "into", looped);

        fs.delete(&["loop"]).unwrap();
        // Its header and the 72 data blocks in it. `into` has the rest.
        assert_eq!(fs.free_blocks().unwrap(), free + 73);
        fs.delete(&["into"]).unwrap();
        // Its header and 72, and both extension blocks with their 28 each.
        assert_eq!(fs.free_blocks().unwrap(), free + 73 + 131);
        assert_eq!(read(&mut fs, "good"), bytes(size, 3));
        fs.delete(&["good"]).unwrap();
        assert_eq!(fs.free_blocks().unwrap(), empty);
    });
}

/// A file that loops is replaced by `create` and `rename`, with and without hard links.
#[test]
fn replaces_files_that_loop() {
    each_type("loop-replaced", |path, _, _| {
        let mut fs = open(&path);
        let empty = fs.free_blocks().unwrap();
        let size = 100 * fs.data_size();
        for name in ["a", "b", "linked", "c"] {
            create(&mut fs, name, &bytes(size, 1));
        }
        link(&mut fs, "link", ST_LINKFILE, "linked");
        for name in ["a", "b", "linked"] {
            let e = extension(&mut fs, name);
            extend(&mut fs, name, e);
        }
        create(&mut fs, "a", &bytes(size, 2));
        fs.rename(&["c"], &["b"]).unwrap();
        create(&mut fs, "linked", &bytes(size, 3));
        for (name, seed) in [("a", 2), ("b", 1), ("link", 3)] {
            assert_eq!(read(&mut fs, name), bytes(size, seed), "{name}");
        }
        for name in ["a", "b", "link", "linked"] {
            fs.delete(&[name]).unwrap();
        }
        assert_eq!(fs.free_blocks().unwrap(), empty);
    });
}

/// Names that share a hash slot, so that their headers are in one chain.
pub(crate) fn colliding(intl: bool, count: usize) -> Vec<String> {
    (0..).map(|i| format!("entry{i:03}")).filter(|n| hash(n.as_bytes(), intl) == 5).take(count).collect()
}

fn try_read(fs: &mut Ffs, path: &str) -> Option<Vec<u8>> {
    let p: Vec<&str> = path.split('/').collect();
    let mut out = Vec::new();
    fs.read(&p, &mut out).ok().map(|()| out)
}

/// Runs `change` on the volume, stopping after each write. Every file of `keeps` is at its
/// path at every stop, and each set of `moves` is at one of its paths.
fn stops(path: &PathBuf, change: impl FnOnce(&mut Ffs), keeps: &[(&str, Vec<u8>)], moves: &[(&[&str], Vec<u8>)], case: &str) {
    after_each_write(path, || unsynced(path), |b| change(&mut open_on(b)), |done| {
        let mut fs = open(path);
        for (name, data) in keeps {
            assert!(try_read(&mut fs, name).as_ref() == Some(data), "{case}: {name} lost after {done} writes");
        }
        for (names, data) in moves {
            let found = names.iter().any(|n| try_read(&mut fs, n).as_ref() == Some(data));
            assert!(found, "{case}: none of {names:?} after {done} writes");
        }
    });
}

/// A cut, or a failed write, during `rename` leaves the file in a directory. The file is
/// the first, the middle or the last of its chain, and so is where it goes.
#[test]
fn a_rename_that_stops_loses_no_file() {
    each_type("stop-rename", |path, _, intl| {
        let names = colliding(intl, 7);
        let mut fs = open(&path);
        fs.mkdir(&["A"], &dated()).unwrap();
        fs.mkdir(&["B"], &dated()).unwrap();
        let mut files = BTreeMap::new();
        for i in 0..3 {
            for (dir, n) in [("A", i), ("B", i + 3)] {
                let name = format!("{dir}/{}", names[n]);
                files.insert(name.clone(), bytes(1000, n as u32 + 10 * i as u32));
                create(&mut fs, &name, &files[&name]);
            }
        }
        let blank = std::fs::read(&path).unwrap();
        let upper = format!("A/{}", names[1].to_uppercase());
        for n in 0..3 {
            let from = format!("A/{}", names[n]);
            let tos = [
                format!("B/{}", names[6]),
                format!("B/{}", names[n]),
                format!("B/{}", names[4]),
                "B/other".to_string(),
                "A/other".to_string(),
                "other".to_string(),
                upper.clone(),
            ];
            for to in &tos {
                if to == &upper && n != 1 {
                    continue;
                }
                std::fs::write(&path, &blank).unwrap();
                let mut keeps = files.clone();
                let data = keeps.remove(&from).unwrap();
                keeps.remove(to);
                let keeps: Vec<(&str, Vec<u8>)> = keeps.iter().map(|(n, d)| (n.as_str(), d.clone())).collect();
                let rename = |fs: &mut Ffs| {
                    let (f, t): (Vec<&str>, Vec<&str>) = (from.split('/').collect(), to.split('/').collect());
                    fs.rename(&f, &t).unwrap();
                };
                stops(&path, rename, &keeps, &[(&[&from, to], data.clone())], &format!("{from} to {to}"));
                let mut want: BTreeMap<String, Vec<u8>> = keeps.iter().map(|(n, d)| (n.to_string(), d.clone())).collect();
                want.insert(to.clone(), data);
                assert_eq!(check(&path), want, "{from} to {to}");
            }
        }
    });
}

#[test]
fn a_directory_move_that_stops_loses_no_file() {
    each_type("stop-dir", |path, _, intl| {
        let names = colliding(intl, 3);
        let mut fs = open(&path);
        fs.mkdir(&["A"], &dated()).unwrap();
        fs.mkdir(&["B"], &dated()).unwrap();
        for dir in [format!("A/{}", names[0]), format!("B/{}", names[1]), format!("A/{}", names[2])] {
            fs.mkdir(&dir.split('/').collect::<Vec<_>>(), &dated()).unwrap();
        }
        let inside = format!("A/{}/f", names[0]);
        create(&mut fs, &inside, b"inside");
        let moved = format!("B/{}/f", names[0]);
        let rename = |fs: &mut Ffs| fs.rename(&["A", &names[0]], &["B", &names[0]]).unwrap();
        stops(&path, rename, &[], &[(&[&inside, &moved], b"inside".to_vec())], "directory");
        check(&path);
    });
}

/// A file with hard links passes to one of them when it is deleted or replaced, and is
/// still there if that stops.
#[test]
fn a_takeover_by_a_hard_link_that_stops_loses_no_file() {
    each_type("stop-takeover", |path, _, intl| {
        let names = colliding(intl, 5);
        let mut fs = open(&path);
        fs.mkdir(&["D"], &dated()).unwrap();
        create(&mut fs, &names[0], b"first");
        create(&mut fs, &names[1], b"linked");
        create(&mut fs, &names[2], b"new");
        link(&mut fs, &names[3], ST_LINKFILE, &names[1]);
        create(&mut fs, &names[4], b"last");
        link(&mut fs, "away", ST_LINKFILE, &names[1]);
        let blank = std::fs::read(&path).unwrap();
        let [first, linked, new, near, last] = &names[..] else { unreachable!() };
        let keeps = [(first.as_str(), b"first".to_vec()), (last.as_str(), b"last".to_vec())];
        let data: [(&[&str], Vec<u8>); 1] = [(&[linked, near, "away"], b"linked".to_vec())];
        // `away` is the newest link, so it takes over first, then the one in the chain.
        for (n, steps) in [(0, 1), (1, 2)] {
            std::fs::write(&path, &blank).unwrap();
            if n == 1 {
                open(&path).delete(&["away"]).unwrap();
            }
            let delete = |fs: &mut Ffs| fs.delete(&[linked]).unwrap();
            let moves: [(&[&str], Vec<u8>); 2] = [data[0].clone(), (&[new.as_str()], b"new".to_vec())];
            stops(&path, delete, &keeps, &moves, &format!("rm {steps}"));
            check_links(&path);
            std::fs::write(&path, &blank).unwrap();
            let replace = |fs: &mut Ffs| fs.rename(&[new], &[linked]).unwrap();
            let moves: [(&[&str], Vec<u8>); 2] = [data[0].clone(), (&[new.as_str(), linked.as_str()], b"new".to_vec())];
            stops(&path, replace, &keeps, &moves, &format!("mv {steps}"));
            check_links(&path);
        }
    });
}

/// `check` doesn't decode links, so each chain is read through the code under test.
fn check_links(path: &PathBuf) {
    let mut fs = open(path);
    for e in fs.list(&[]).unwrap() {
        if e.kind != Kind::Dir {
            assert!(try_read(&mut fs, &e.name).is_some(), "{}", e.name);
        }
    }
}

/// A move to another chain needs a block for the moment it takes. Replacing a file frees one.
#[test]
fn rename_on_a_full_volume() {
    let path = image("full-rename.hdf", 1, 3);
    let mut fs = open(&path);
    fs.mkdir(&["D"], &dated()).unwrap();
    create(&mut fs, "a", b"a");
    create(&mut fs, "b", b"b");
    let free = fs.free_blocks().unwrap();
    let needs = |n: u64| 1 + n + n.saturating_sub(72).div_ceil(72);
    let n = (0..free).rev().find(|&n| needs(n) <= free).unwrap();
    fs.create(&["big"], n * 512, &mut io::repeat(1), &dated()).unwrap();
    for i in 0..fs.free_blocks().unwrap() {
        create(&mut fs, &format!("fill{i}"), b"");
    }
    assert_eq!(fs.free_blocks().unwrap(), 0);
    let before = check(&path);
    let e = fs.rename(&["a"], &["D", "a"]).unwrap_err();
    assert_eq!(e.kind(), io::ErrorKind::StorageFull);
    assert_eq!(check(&path), before);
    fs.rename(&["a"], &["b"]).unwrap();
    assert_eq!(read(&mut fs, "b"), b"a");
    check(&path);
}

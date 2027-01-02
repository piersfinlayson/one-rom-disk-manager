//! Tests on disks written by each drive's own DOS in VICE, and
//! on GEOS files from cc65 that VICE's c1541 wrote to a disk. test/vice.py
//! makes them. Every change is checked by `check`, which decodes the disk
//! without the code under test.

use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use super::files::{self, Files};
use super::*;
use crate::backend::{Backend, Ended};
use crate::disk::Disk;
use crate::fs::{Device, Filesystem, Kind};

#[path = "geos_tests.rs"]
mod geos_tests;
#[path = "stop_tests.rs"]
mod stop_tests;

const SECTOR: usize = 256;

/// A disk in memory. A copy is the same disk.
#[derive(Clone)]
struct Memory(Arc<Mutex<Vec<u8>>>);

impl Backend for Memory {
    fn source(&self) -> String {
        "memory".into()
    }

    fn sector_size(&self) -> usize {
        SECTOR
    }

    fn sector_count(&self) -> u64 {
        (self.0.lock().unwrap().len() / SECTOR) as u64
    }

    fn max_sectors(&self) -> u32 {
        40
    }

    fn read(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()> {
        buf.copy_from_slice(&self.0.lock().unwrap()[lba as usize * SECTOR..][..buf.len()]);
        Ok(())
    }

    fn write(&mut self, lba: u64, buf: &[u8]) -> io::Result<()> {
        self.0.lock().unwrap()[lba as usize * SECTOR..][..buf.len()].copy_from_slice(buf);
        Ok(())
    }

    fn ended(&self) -> Arc<Ended> {
        Arc::new(Ended::default())
    }
}

impl Memory {
    fn open(&self, f: &'static Format) -> Files {
        let bytes = self.0.lock().unwrap().len() as u64;
        let disk = Arc::new(Disk::new(Box::new(self.clone())));
        let larger = commodore::d1541_40();
        let layout = if bytes == larger.bytes() { larger } else { f.layout().unwrap() };
        files::open(Device::new(disk, 0, bytes, SECTOR, 0), f, layout).unwrap()
    }

    fn bytes(&self) -> Vec<u8> {
        self.0.lock().unwrap().clone()
    }
}

/// A disk from its sectors that aren't blank, as test/vice.py stores them.
fn stored(f: &Format, text: &str) -> Memory {
    let mut image = vec![0; f.layout().unwrap().bytes() as usize];
    for line in text.lines() {
        let (n, hex) = line.split_once(' ').unwrap();
        let at = n.parse::<usize>().unwrap() * SECTOR;
        for (i, pair) in hex.as_bytes().chunks(2).enumerate() {
            image[at + i] = u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap();
        }
    }
    Memory(Arc::new(Mutex::new(image)))
}

fn blank(f: &Format, name: &[u8], id: [u8; 2]) -> Memory {
    let layout = f.layout().unwrap();
    let mut image = vec![0; layout.bytes() as usize];
    for (n, data) in f.empty(&layout, name, id) {
        image[n as usize * SECTOR..][..SECTOR].copy_from_slice(&data);
    }
    Memory(Arc::new(Mutex::new(image)))
}

/// In the order of FORMATS.
const REAL: [&str; 8] = [
    include_str!("testdata/real-1541.txt"),
    include_str!("testdata/real-1571.txt"),
    include_str!("testdata/real-1581.txt"),
    include_str!("testdata/real-2040.txt"),
    include_str!("testdata/real-8050.txt"),
    include_str!("testdata/real-8250.txt"),
    include_str!("testdata/real-D9060.txt"),
    include_str!("testdata/real-D9090.txt"),
];
/// The same, without the hard disks.
const FULL: [&str; 6] = [
    include_str!("testdata/full-1541.txt"),
    include_str!("testdata/full-1571.txt"),
    include_str!("testdata/full-1581.txt"),
    include_str!("testdata/full-2040.txt"),
    include_str!("testdata/full-8050.txt"),
    include_str!("testdata/full-8250.txt"),
];
const RECORDS: &[u8] = include_bytes!("testdata/records.cvt");
const SINGLE: &[u8] = include_bytes!("testdata/single.cvt");

/// An image read without the code under test.
struct Raw<'a> {
    image: &'a [u8],
    layout: Layout,
}

impl Raw<'_> {
    fn at(&self, t: u8, s: u8) -> usize {
        let track = self.layout.track(t as u16).unwrap_or_else(|| panic!("no track {t}"));
        assert!((s as u32) < track.sectors, "no sector {s} on track {t}");
        (track.first as usize + s as usize) * SECTOR
    }

    fn sector(&self, t: u8, s: u8) -> &[u8] {
        &self.image[self.at(t, s)..][..SECTOR]
    }

    fn chain(&self, mut t: u8, mut s: u8) -> Vec<(u8, u8)> {
        let mut v = Vec::new();
        let mut seen = BTreeSet::new();
        while t != 0 {
            assert!(seen.insert((t, s)), "{t}/{s} is in a loop");
            v.push((t, s));
            (t, s) = (self.sector(t, s)[0], self.sector(t, s)[1]);
        }
        v
    }

    /// The entries of the directory on `track`, with the directory's sectors.
    fn directory(&self, track: u8) -> (Vec<&[u8]>, Vec<(u8, u8)>) {
        let first = match self.layout.kind {
            commodore::D1581 => 3,
            commodore::D9060 | commodore::D9090 => 10,
            _ => 1,
        };
        let sectors = self.chain(track, first);
        let entries = sectors.iter().flat_map(|&(t, s)| self.sector(t, s).chunks(32)).filter(|e| e[2] != 0);
        (entries.collect(), sectors)
    }

    /// The sectors of the header and the map of the directory on `track`.
    fn own(&self, track: u8) -> Vec<(u8, u8)> {
        match self.layout.kind {
            commodore::D1581 => vec![(track, 0), (track, 1), (track, 2)],
            commodore::D8050 => vec![(39, 0), (38, 0), (38, 3)],
            commodore::D8250 => vec![(39, 0), (38, 0), (38, 3), (38, 6), (38, 9)],
            commodore::D9060 | commodore::D9090 => {
                let mut v = vec![(76, 20)];
                let (mut t, mut s) = (1, 0);
                while t != 0xFF {
                    v.push((t, s));
                    (t, s) = (self.sector(t, s)[0], self.sector(t, s)[1]);
                }
                v
            }
            _ => vec![(track, 0)],
        }
    }

    /// The free sectors in the map on `track`, whose counts are checked.
    fn free(&self, track: u8, tracks: std::ops::RangeInclusive<u8>) -> BTreeSet<(u8, u8)> {
        let mut free = BTreeSet::new();
        for t in tracks {
            let (count, bits) = match self.layout.kind {
                commodore::D1581 => {
                    let e = &self.sector(track, if t <= 40 { 1 } else { 2 })[16 + (t as usize - 1) % 40 * 6..];
                    (e[0], &e[1..6])
                }
                commodore::D8050 | commodore::D8250 => {
                    let n = t as usize - 1;
                    let e = &self.sector(38, [0, 3, 6, 9][n / 50])[6 + n % 50 * 5..];
                    (e[0], &e[1..5])
                }
                commodore::D9060 | commodore::D9090 => {
                    let heads = self.layout.tracks()[0].sectors as usize / 32;
                    let maps = self.own(track);
                    for head in 0..heads {
                        let n = t as usize * heads + head;
                        let map = maps[1 + n / 48];
                        let e = &self.sector(map.0, map.1)[16 + n % 48 * 5..];
                        let on = (0..32).filter(|s| e[1 + s / 8] >> (s % 8) & 1 == 1);
                        let on: Vec<_> = on.map(|s| (t, (head * 32 + s) as u8)).collect();
                        assert_eq!(on.len(), e[0] as usize, "track {t} head {head}'s count");
                        free.extend(on);
                    }
                    continue;
                }
                _ if t <= 35 => {
                    let e = &self.sector(18, 0)[t as usize * 4..];
                    (e[0], &e[1..4])
                }
                _ => (self.sector(18, 0)[0xDD + t as usize - 36], &self.sector(53, 0)[(t as usize - 36) * 3..][..3]),
            };
            let on = (0..bits.len() as u8 * 8).filter(|s| bits[*s as usize / 8] >> (s % 8) & 1 == 1);
            let on: Vec<_> = on.map(|s| (t, s)).collect();
            assert_eq!(on.len(), count as usize, "track {t}'s count");
            free.extend(on);
        }
        free
    }

    /// Checks a directory: no sector belongs to two files or is marked free, and
    /// each file's count is right. Returns the sectors marked used that nothing
    /// has.
    fn check(&self, track: u8, tracks: std::ops::RangeInclusive<u8>) -> usize {
        let (entries, mut sectors) = self.directory(track);
        sectors.extend(self.own(track));
        for e in entries {
            let mut own = Vec::new();
            match e[2] & 0x87 {
                0x85 => {
                    let blocks = e[30] as u16 | (e[31] as u16) << 8;
                    let last = e[3] + (blocks / 40) as u8 - 1;
                    own.extend((e[3]..=last).flat_map(|t| (0..40).map(move |s| (t, s))));
                    assert_eq!(self.check(e[3], e[3]..=last), 0);
                }
                0x81..=0x84 => {
                    own = self.chain(e[3], e[4]);
                    if e[2] & 7 == 4 {
                        let data = own.clone();
                        let sides = self.chain(e[21], e[22]);
                        own.extend(&sides);
                        self.check_index(e, &data, &sides);
                    } else if e[24] != 0 {
                        own.extend(self.chain(e[21], e[22]));
                        if e[23] == 1 {
                            let records = self.sector(e[3], e[4])[2..].chunks(2);
                            records.filter(|r| r[0] != 0).for_each(|r| own.extend(self.chain(r[0], r[1])));
                        }
                    }
                }
                _ => continue,
            }
            assert_eq!(own.len(), e[30] as usize | (e[31] as usize) << 8, "{:?}'s blocks", &e[5..21]);
            sectors.extend(own);
        }
        let used: BTreeSet<_> = sectors.iter().copied().collect();
        assert_eq!(used.len(), sectors.len(), "a sector is used twice");
        let free = self.free(track, tracks.clone());
        assert!(used.is_disjoint(&free), "used sectors are marked free: {:?}", used.intersection(&free));
        let all: usize = tracks.map(|t| self.layout.track(t as u16).unwrap().sectors as usize).sum();
        // The rest of a 1571's second directory track is kept for its map.
        let kept = if self.layout.kind == commodore::D1571 { 19 } else { 0 };
        all - free.len() - used.len() - kept
    }

    /// Checks a REL file's side sectors against its data.
    fn check_index(&self, e: &[u8], data: &[(u8, u8)], sides: &[(u8, u8)]) {
        let pairs = |b: &[u8]| b.chunks(2).map(|p| (p[0], p[1])).filter(|p| p.0 != 0).collect::<Vec<_>>();
        let mut sides = sides;
        if matches!(self.layout.kind, commodore::D1581 | commodore::D8250 | commodore::D9060 | commodore::D9090) {
            let top = self.sector(sides[0].0, sides[0].1);
            sides = &sides[1..];
            assert_eq!(top[2], 0xFE);
            assert_eq!(pairs(&top[3..255]), sides.iter().step_by(6).copied().collect::<Vec<_>>());
        }
        assert_eq!(sides.len(), data.len().div_ceil(120));
        for (i, (s, data)) in sides.iter().zip(data.chunks(120)).enumerate() {
            let b = self.sector(s.0, s.1);
            assert_eq!((b[2], b[3]), ((i % 6) as u8, e[23]));
            assert_eq!(pairs(&b[4..16]), sides.chunks(6).nth(i / 6).unwrap());
            assert_eq!(pairs(&b[16..]), data);
            if b[0] == 0 {
                assert_eq!(b[1] as usize, 15 + data.len() * 2);
            }
        }
    }
}

/// Checks an entire disk. Returns the sectors marked used that nothing has.
fn check(f: &Format, m: &Memory) -> usize {
    let image = m.bytes();
    let layout = f.layout().unwrap();
    let last = layout.tracks().last().unwrap().number as u8;
    Raw { image: &image, layout }.check(f.track as u8, 1..=last)
}

fn new(t: FileType) -> fs::Attributes {
    fs::Attributes::Cbm(Attributes::new(t))
}

fn rel(record_length: u8) -> fs::Attributes {
    fs::Attributes::Cbm(Attributes { record_length, ..Attributes::new(FileType::Rel) })
}

fn cbm(e: &fs::Entry) -> &Attributes {
    match &e.attributes {
        fs::Attributes::Cbm(a) => a,
        _ => panic!("not a Commodore file"),
    }
}

fn create(fs: &mut Files, path: &[&str], data: &[u8], a: &fs::Attributes) {
    fs.create(path, data.len() as u64, &mut &data[..], a).unwrap();
}

fn read(fs: &mut Files, path: &[&str]) -> Vec<u8> {
    let mut v = Vec::new();
    fs.read(path, &mut v).unwrap();
    v
}

fn bytes(n: usize, seed: u32) -> Vec<u8> {
    (0..n as u32).map(|i| (i.wrapping_mul(2_654_435_761).wrapping_add(seed) >> 13) as u8).collect()
}

/// BASIC's PRINT# of a string and a number.
fn printed(text: &str, n: u32) -> String {
    format!("{text} {n} \r")
}

/// The first files test/vice.py's program wrote on each disk, in order.
fn basic_files() -> Vec<(String, FileType, Vec<u8>)> {
    let mut v = vec![
        ("BOOT".to_string(), FileType::Prg, (0..1000).map(|i| i as u8).collect()),
        ("SCORES".into(), FileType::Seq, (1..=30).map(|i| printed("LINE", i)).collect::<String>().into_bytes()),
        ("EXACTLY 255".into(), FileType::Seq, (1..=255).collect()),
    ];
    v.extend((1..=12).map(|i| (format!("FILE {i}"), FileType::Seq, printed("", i).into_bytes())));
    v
}

/// A REL file's contents, with the records `at` written and the rest empty.
fn records(length: usize, count: usize, at: impl Iterator<Item = u32>) -> Vec<u8> {
    let mut v = vec![0; length * count];
    v.iter_mut().step_by(length).for_each(|b| *b = 0xFF);
    for i in at {
        let r = printed("RECORD", i);
        v[(i as usize - 1) * length..][..r.len()].copy_from_slice(r.as_bytes());
    }
    v
}

#[test]
fn reads_disks_dos_wrote() {
    for (f, text) in FORMATS.iter().zip(REAL) {
        let m = stored(f, text);
        let mut fs = m.open(f);
        assert_eq!(fs.volume().unwrap().name, "REAL DISK");
        let is_1581 = f.version == b'D';
        let last = f.layout().unwrap().tracks().last().unwrap().number as u8;
        let image = m.bytes();
        let mut free = Raw { image: &image, layout: f.layout().unwrap() }.free(f.track as u8, 1..=last);
        free.retain(|p| p.0 != f.track as u8 || f.map == MapKind::HardDisk);
        assert_eq!(fs.free_blocks().unwrap(), free.len() as u64);
        let list = fs.list(&[]).unwrap();
        let mut want: Vec<_> = basic_files().iter().map(|(n, t, d)| (n.clone(), *t, d.len().div_ceil(254) as u16)).collect();
        // DOS 1 adds a carriage return to a file that ends with a full sector.
        want.push(("EXACTLY 254".into(), FileType::Usr, if f.version == 1 { 2 } else { 1 }));
        want.insert(4, ("A/B \u{C1}^_\\".into(), FileType::Prg, 1));
        // A super side sector is one more.
        let super_side = (f.groups > 1) as u16;
        if f.groups > 0 {
            want.push(("LEVELS".into(), FileType::Rel, 13 + super_side));
            want.push(("BIG RECORDS".into(), FileType::Rel, 228 + super_side));
        }
        if is_1581 {
            want.push(("DATA".into(), FileType::Partition, 400));
        }
        want.push(("UNFINISHED".into(), FileType::Seq, 0));
        // GONE's entry is used again by the next file.
        let mut got: Vec<_> = list.iter().map(|e| (e.name.clone(), cbm(e).file_type, cbm(e).blocks)).collect();
        got.sort_by_key(|e| e.0.clone());
        want.sort_by_key(|e| e.0.clone());
        assert_eq!(got, want);
        for e in &list {
            assert_eq!(cbm(e).closed, e.name != "UNFINISHED", "{}", e.name);
            assert_eq!(e.kind == Kind::Dir, e.name == "DATA");
        }

        for (name, _, data) in basic_files() {
            assert_eq!(read(&mut fs, &[&name]), data, "{name}");
        }
        assert_eq!(read(&mut fs, &["A/B \u{C1}^_\\"]), b"Y\r");
        let added = if f.version == 1 { &b"\r"[..] } else { b"" };
        assert_eq!(read(&mut fs, &["EXACTLY 254"]), [&(1..=254).collect::<Vec<_>>(), added].concat());
        if f.groups > 0 {
            assert_eq!(cbm(&fs.stat(&["LEVELS"]).unwrap()).record_length, 100);
            assert_eq!(read(&mut fs, &["LEVELS"]), records(100, 30, (1..=30).step_by(3)));
            assert_eq!(read(&mut fs, &["BIG RECORDS"]), records(254, 226, (1..=250).step_by(25)));
        }
        let e = fs.read(&["UNFINISHED"], &mut io::sink()).unwrap_err();
        assert_eq!(e.to_string(), "is an unclosed file. Use validate to delete it");
        assert_eq!(fs.stat(&["GONE"]).unwrap_err().kind(), io::ErrorKind::NotFound);
        if is_1581 {
            assert_eq!(read(&mut fs, &["DATA", "INNER"]), (0..600).map(|i| i as u8).collect::<Vec<_>>());
            assert_eq!(fs.list(&["DATA"]).unwrap().len(), 1);
            assert_eq!(fs.read(&["DATA"], &mut io::sink()).unwrap_err().kind(), io::ErrorKind::IsADirectory);
        }
    }
}

/// The client's disk is the drive's own, byte for byte but for what is after
/// the end of a file, when both write the same files in the same order.
#[test]
fn writes_what_dos_wrote() {
    for (f, text) in FORMATS.iter().zip(REAL) {
        let m = blank(f, b"REAL DISK", *b"RD");
        let mut fs = m.open(f);
        let files = basic_files();
        for (name, t, data) in &files[..3] {
            create(&mut fs, &[name], data, &new(*t));
        }
        create(&mut fs, &["GONE"], b"X\r", &new(FileType::Seq));
        for (name, t, data) in &files[3..] {
            create(&mut fs, &[name], data, &new(*t));
        }
        fs.delete(&["GONE"]).unwrap();
        create(&mut fs, &["A/B \u{C1}^_\\"], b"Y\r", &new(FileType::Prg));
        if f.groups > 0 {
            create(&mut fs, &["LEVELS"], &records(100, 30, (1..=30).step_by(3)), &rel(100));
        }
        assert_eq!(check(f, &m), 0);
        let (got, want) = (m.bytes(), stored(f, text).bytes());
        let layout = f.layout().unwrap();
        let (g, w) = (Raw { image: &got, layout: layout.clone() }, Raw { image: &want, layout });
        for (e, x) in g.directory(f.track as u8).0.iter().zip(w.directory(f.track as u8).0) {
            // The link in a sector's first entry is the directory's.
            assert_eq!(e[2..], x[2..], "{}", f.layout);
            assert_eq!(g.chain(e[3], e[4]), w.chain(x[3], x[4]));
            if e[2] & 7 == 4 {
                for (t, s) in g.chain(e[21], e[22]) {
                    assert_eq!(g.sector(t, s), w.sector(t, s));
                }
            }
        }
    }
}

/// Fills a disk with one file as DOS did, from the map it started with.
#[test]
fn uses_the_sectors_dos_uses() {
    for (f, text) in FORMATS.iter().zip(FULL) {
        let m = stored(f, text);
        let mut fs = m.open(f);
        assert_eq!(fs.free_blocks().unwrap(), 0);
        assert_eq!(check(f, &m), 0);
        let rest = fs.stat(&["REST"]).unwrap();
        let blocks = cbm(&rest).blocks as usize;
        let data = read(&mut fs, &["REST"]);
        assert_eq!(data.len().div_ceil(254), blocks);
        let e = fs.create(&["MORE"], 1, &mut io::repeat(1), &new(FileType::Seq)).unwrap_err();
        assert_eq!(e.to_string(), "the volume is full");
        let before = m.bytes();
        fs.delete(&["REST"]).unwrap();
        assert_eq!(fs.free_blocks().unwrap(), blocks as u64);
        create(&mut fs, &["REST"], &data, &new(FileType::Seq));
        assert_eq!(check(f, &m), 0);
        let after = m.bytes();
        // Only the bytes after the end of a file differ, and they are 0.
        let differ: Vec<_> = (0..before.len()).filter(|&i| before[i] != after[i]).collect();
        assert!(differ.iter().all(|&i| after[i] == 0 && i / SECTOR == differ[0] / SECTOR), "{} {:?}", f.layout, &differ[..8]);
    }
}

#[test]
fn changes() {
    for f in FORMATS {
        let m = blank(f, b"CHANGES", *b"CH");
        let mut fs = m.open(f);
        let free = fs.free_blocks().unwrap();
        let mut want = BTreeMap::new();
        for (i, n) in [0, 1, 253, 254, 255, 508, 40_000].into_iter().enumerate() {
            let name = format!("F{i}");
            let data = bytes(n, i as u32);
            create(&mut fs, &[&name], &data, &new([FileType::Seq, FileType::Prg, FileType::Usr][i % 3]));
            want.insert(name, data);
        }
        let mut locked = Attributes::new(FileType::Prg);
        locked.locked = true;
        create(&mut fs, &["LOCKED"], b"x", &fs::Attributes::Cbm(locked.clone()));
        want.insert("LOCKED".into(), b"x".to_vec());
        let rels = [("R1", 1, 0), ("R2", 77, 77 * 1000), ("R3", 254, 254 * 121), ("R4", 10, 25)];
        for (name, length, size) in rels.into_iter().filter(|_| f.groups > 0) {
            let mut data = bytes(size, 9);
            create(&mut fs, &[name], &data, &rel(length));
            // The last record is filled, and a file without any has an empty one.
            data.resize(size.next_multiple_of(length as usize), 0);
            want.insert(name.into(), if size == 0 { vec![0xFF] } else { data });
        }
        assert_eq!(check(f, &m), 0);
        let a = fs.stat(&["LOCKED"]).unwrap();
        assert_eq!(cbm(&a), &Attributes { blocks: 1, ..locked });

        // Replaced with a file of another size, and one REL with a SEQ.
        for (name, n) in [("F6", 300), ("F1", 9_000), ("R2", 5)] {
            create(&mut fs, &[name], &bytes(n, 77), &new(FileType::Seq));
            want.insert(name.into(), bytes(n, 77));
        }
        fs.delete(&["F2"]).unwrap();
        want.remove("F2");
        fs.rename(&["F3"], &["RENAMED"]).unwrap();
        let data = want.remove("F3").unwrap();
        want.insert("RENAMED".into(), data);
        fs.rename(&["F4"], &["F5"]).unwrap();
        let data = want.remove("F4").unwrap();
        want.insert("F5".into(), data);
        fs.rename(&["F5"], &["F5"]).unwrap();
        assert_eq!(check(f, &m), 0);

        let mut fs = m.open(f);
        let names: BTreeSet<_> = fs.list(&[]).unwrap().into_iter().map(|e| e.name).collect();
        assert_eq!(names, want.keys().cloned().collect());
        for (name, data) in &want {
            assert_eq!(&read(&mut fs, &[name]), data, "{} {name}", f.layout);
        }
        for name in want.keys() {
            fs.delete(&[name]).unwrap();
        }
        assert_eq!(check(f, &m), 0);
        // The directory keeps its second sector, which is one files could use only on
        // a hard disk.
        let kept = (f.map == MapKind::HardDisk) as u64;
        assert_eq!(fs.free_blocks().unwrap(), free - kept, "{}", f.layout);
    }
}

#[test]
fn names_as_typed() {
    let f = &FORMATS[0];
    let m = blank(f, b"NAMES", *b"NA");
    let mut fs = m.open(f);
    for name in ["BOOT", "B\u{CF}\u{CF}T", "ONE\u{1}"] {
        create(&mut fs, &[name], name.as_bytes(), &new(FileType::Prg));
    }
    let (_, a) = convert::file(SINGLE).unwrap();
    create(&mut fs, &["single"], SINGLE, &fs::Attributes::Cbm(a));
    let mut name = |typed: &str| fs.on_disk(&[], typed).map_err(|e| e.to_string());
    assert_eq!(name("boot").unwrap(), "BOOT");
    assert_eq!(name("b\u{1FB7D}\u{1FB7D}t").unwrap(), "B\u{CF}\u{CF}T");
    assert_eq!(name("oneA").unwrap(), "ONE\u{1}");
    assert_eq!(name("New").unwrap(), "NEW");
    // GEOS displays small letters. A C64 displays them as graphics.
    assert_eq!(name("Single").unwrap(), "single");
    assert_eq!(name(&names::display("single")).unwrap(), "single");
    assert_eq!(name("a*").unwrap_err(), "names can't contain , * ? = or :");
    assert_eq!(read(&mut fs, &["B\u{CF}\u{CF}T"]), "B\u{CF}\u{CF}T".as_bytes());
    assert_eq!(fs.stat(&["boot"]).unwrap_err().kind(), io::ErrorKind::NotFound);
}

/// A Convert file with the block count a disk has in it.
fn with_blocks(cvt: &[u8], blocks: u8) -> Vec<u8> {
    let mut v = cvt.to_vec();
    v[28] = blocks;
    v
}

#[test]
fn geos_files() {
    let f = &FORMATS[0];
    // c1541 writes 0 for a file's blocks.
    let m = stored(f, include_str!("testdata/geos-1541.txt"));
    let mut fs = m.open(f);
    let list = fs.list(&[]).unwrap();
    assert_eq!(list.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(), ["Records Test", "single"]);
    let date = |e: &fs::Entry| e.attributes.date().unwrap().to_local().to_string();
    assert_eq!([date(&list[0]), date(&list[1])], ["1988-08-19 13:35:00", "2024-02-29 23:59:00"]);
    assert_eq!([cbm(&list[0]).file_type, cbm(&list[1]).file_type], [FileType::Usr, FileType::Prg]);
    assert_eq!(read(&mut fs, &["Records Test"]), RECORDS);
    // c1541 writes entire sectors of a file without records.
    let single = read(&mut fs, &["single"]);
    assert_eq!(single[..SINGLE.len()], *SINGLE);
    assert_eq!(single.len(), SINGLE.len().next_multiple_of(254));

    for f in FORMATS {
        let m = blank(f, b"GEOS", *b"GE");
        let mut fs = m.open(f);
        let free = fs.free_blocks().unwrap();
        for (cvt, blocks) in [(RECORDS, 8), (SINGLE, 2)] {
            let (name, a) = convert::file(cvt).unwrap();
            let a = fs::Attributes::Cbm(a);
            create(&mut fs, &[&name], cvt, &a);
            assert_eq!(check(f, &m), 0);
            assert_eq!(read(&mut fs, &[&name]), with_blocks(cvt, blocks));
            // Under another name, then replaced.
            create(&mut fs, &["Other"], cvt, &a);
            create(&mut fs, &["Other"], cvt, &a);
            assert_eq!(check(f, &m), 0);
            fs.delete(&["Other"]).unwrap();
        }
        fs.rename(&["single"], &["Lower case"]).unwrap();
        assert!(fs.stat(&["Lower case"]).is_ok());
        fs.delete(&["Records Test"]).unwrap();
        fs.delete(&["Lower case"]).unwrap();
        assert_eq!(check(f, &m), 0);
        assert_eq!(fs.free_blocks().unwrap(), free);

        let (_, a) = convert::file(RECORDS).unwrap();
        let a = fs::Attributes::Cbm(a);
        let before = m.bytes();
        for (data, why) in [
            (&RECORDS[..RECORDS.len() - 1], "the file is damaged"),
            (&RECORDS[..300], "not a Convert file"),
            (&RECORDS[1..], "not a Convert file"),
        ] {
            let e = fs.create(&["Bad"], data.len() as u64, &mut &data[..], &a).unwrap_err();
            assert_eq!(e.to_string(), why);
            assert_eq!(m.bytes(), before);
        }
    }
    assert!(convert::file(&bytes(254, 1)).is_none());
}

#[test]
fn partitions() {
    let f = &FORMATS[2];
    // One that DOS made, formatted and wrote a file in.
    let real = stored(f, REAL[2]);
    let m = blank(f, b"PARTITIONS", *b"PA");
    let layout = f.layout().unwrap();
    let area = Area { track: 10, first: 10, last: 19 };
    let mut image = real.bytes();
    let start = layout.track(10).unwrap().first as usize * SECTOR;
    let want = image[start..start + 4 * SECTOR].to_vec();
    image[start..start + 80 * SECTOR].fill(0);
    *real.0.lock().unwrap() = image;
    let disk = real.open(f);
    drop(disk);
    for (n, data) in f.empty_area(&layout, &area, b"INSIDE", *b"IN") {
        real.0.lock().unwrap()[n as usize * SECTOR..][..SECTOR].copy_from_slice(&data);
    }
    let inner: Vec<u8> = (0..600).map(|i| i as u8).collect();
    create(&mut real.open(f), &["DATA", "INNER"], &inner, &new(FileType::Prg));
    let got = real.bytes()[start..start + 4 * SECTOR].to_vec();
    let differ: Vec<_> = (0..got.len()).filter(|&i| got[i] != want[i]).map(|i| (i, got[i], want[i])).collect();
    assert!(differ.is_empty(), "{differ:x?}");

    let mut fs = m.open(f);
    let free = fs.free_blocks().unwrap();
    let dir = |n| fs::Attributes::Cbm(Attributes::directory(n));
    fs.mkdir(&["OUTER"], &dir(400)).unwrap();
    fs.mkdir(&["OUTER", "INNER"], &dir(120)).unwrap();
    assert_eq!(fs.free_blocks().unwrap(), free - 400);
    create(&mut fs, &["OUTER", "INNER", "F"], &bytes(20_000, 1), &new(FileType::Prg));
    create(&mut fs, &["OUTER", "F"], &bytes(30_000, 2), &rel(100));
    create(&mut fs, &["F"], &bytes(500_000, 3), &new(FileType::Seq));
    assert_eq!(check(f, &m), 0);
    assert_eq!(read(&mut fs, &["OUTER", "INNER", "F"]), bytes(20_000, 1));
    assert_eq!(read(&mut fs, &["OUTER", "F"]), bytes(30_000, 2));
    assert_eq!(fs.on_disk(&["OUTER", "INNER"], "f").unwrap(), "F");
    assert_eq!(fs.on_disk(&["OUTER"], "new").unwrap(), "NEW");
    let e = fs.stat(&["OUTER"]).unwrap();
    assert_eq!((e.kind, cbm(&e).blocks), (Kind::Dir, 400));

    let kind = |r: io::Result<()>| r.unwrap_err().kind();
    assert_eq!(kind(fs.delete(&["OUTER"])), io::ErrorKind::DirectoryNotEmpty);
    assert_eq!(kind(fs.mkdir(&["OUTER"], &dir(120))), io::ErrorKind::AlreadyExists);
    assert_eq!(kind(fs.mkdir(&["X"], &dir(130))), io::ErrorKind::InvalidInput);
    assert_eq!(kind(fs.mkdir(&["X"], &dir(80))), io::ErrorKind::InvalidInput);
    assert_eq!(fs.mkdir(&["X"], &dir(1600)).unwrap_err().to_string(), "not enough contiguous free space for 1600 blocks");
    assert_eq!(kind(fs.rename(&["F"], &["OUTER", "G"])), io::ErrorKind::CrossesDevices);
    assert_eq!(kind(fs.rename(&["F"], &["OUTER"])), io::ErrorKind::AlreadyExists);
    assert_eq!(kind(fs.create(&["F", "X"], 0, &mut io::empty(), &new(FileType::Prg))), io::ErrorKind::NotADirectory);
    assert_eq!(kind(fs.create(&["OUTER"], 0, &mut io::empty(), &new(FileType::Prg))), io::ErrorKind::IsADirectory);
    // More than is free in the partition, with room outside it.
    assert_eq!(kind(fs.create(&["OUTER", "B"], 80_000, &mut io::repeat(1), &new(FileType::Prg))), io::ErrorKind::StorageFull);

    fs.rename(&["OUTER"], &["RENAMED"]).unwrap();
    fs.delete(&["RENAMED", "INNER", "F"]).unwrap();
    fs.delete(&["RENAMED", "INNER"]).unwrap();
    fs.delete(&["RENAMED", "F"]).unwrap();
    fs.delete(&["RENAMED"]).unwrap();
    fs.delete(&["F"]).unwrap();
    assert_eq!(check(f, &m), 0);
    assert_eq!(fs.free_blocks().unwrap(), free);

    let e = blank(&FORMATS[0], b"X", *b"XX").open(&FORMATS[0]).mkdir(&["D"], &dir(120)).unwrap_err();
    assert_eq!(e.to_string(), "directories require a 1581 drive");
}

#[test]
fn full_directories_and_disks() {
    // A hard disk's directory can use every track.
    for (f, most) in FORMATS.iter().zip([144, 144, 296, 152, 224, 224]) {
        let m = blank(f, b"FULL", *b"FU");
        let mut fs = m.open(f);
        for i in 0..most {
            create(&mut fs, &[&format!("F{i}")], b"x", &new(FileType::Seq));
        }
        assert_eq!(check(f, &m), 0);
        let before = m.bytes();
        let e = fs.create(&["MORE"], 1, &mut io::repeat(1), &new(FileType::Seq)).unwrap_err();
        assert_eq!(e.to_string(), "the directory is full");
        // One that is replaced doesn't use another entry.
        let free = fs.free_blocks().unwrap();
        let e = fs.create(&["F0"], (free + 1) * 254, &mut io::repeat(1), &new(FileType::Seq)).unwrap_err();
        assert_eq!(e.to_string(), "the volume is full");
        assert_eq!(m.bytes(), before);
        fs.create(&["F0"], free * 254, &mut io::repeat(1), &new(FileType::Seq)).unwrap();
        assert_eq!((fs.free_blocks().unwrap(), check(f, &m)), (1, 0));
    }
}

/// A file that fills a hard disk uses the directory's track last, from its first head.
/// The same file was checked against the one each drive's DOS wrote.
#[test]
fn a_file_that_fills_a_hard_disk() {
    for f in &FORMATS[6..] {
        let m = blank(f, b"FULL", *b"FU");
        let mut fs = m.open(f);
        let free = fs.free_blocks().unwrap();
        fs.create(&["ALL"], free * 254, &mut io::repeat(1), &new(FileType::Seq)).unwrap();
        assert_eq!((fs.free_blocks().unwrap(), check(f, &m)), (0, 0));
        let image = m.bytes();
        let raw = Raw { image: &image, layout: f.layout().unwrap() };
        let (t, s) = start(f, &m, 76, "ALL");
        let places = raw.chain(t, s);
        assert_eq!(places[..4], [(77, 10), (77, 20), (77, 30), (77, 7)]);
        let shared = places.iter().position(|p| p.0 == 76).unwrap();
        assert_eq!(places[shared], (76, 11));
        assert!(places[shared..].iter().all(|p| p.0 == 76));
    }
}

#[test]
fn a_copy_that_fails_leaves_the_old_file() {
    /// A PC file that can't be read after its first bytes.
    struct Failing(usize);
    impl io::Read for Failing {
        fn read(&mut self, b: &mut [u8]) -> io::Result<usize> {
            let n = b.len().min(self.0);
            self.0 -= n;
            if n == 0 { Err(io::Error::other("unreadable")) } else { Ok(n) }
        }
    }
    for f in FORMATS {
        let m = blank(f, b"FAILS", *b"FA");
        let mut fs = m.open(f);
        create(&mut fs, &["KEEP"], b"old", &new(FileType::Prg));
        let free = fs.free_blocks().unwrap();
        for a in [new(FileType::Prg), rel(20)] {
            for name in ["KEEP", "NEW"] {
                fs.create(&[name], 20_000, &mut Failing(9_000), &a).unwrap_err();
            }
        }
        assert_eq!((check(f, &m), fs.free_blocks().unwrap()), (0, free));
        assert_eq!(read(&mut fs, &["KEEP"]), b"old");
        assert_eq!(fs.list(&[]).unwrap().len(), 1);
    }
}

#[test]
fn damaged_disks() {
    let f = &FORMATS[0];
    let m = blank(f, b"DAMAGED", *b"DA");
    let mut fs = m.open(f);
    create(&mut fs, &["LOOP"], &bytes(1000, 1), &new(FileType::Prg));
    create(&mut fs, &["OUTSIDE"], &bytes(1000, 1), &new(FileType::Prg));
    let layout = f.layout().unwrap();
    let at = |t: u16, s: usize| (layout.track(t).unwrap().first as usize + s) * SECTOR;
    let image = m.bytes();
    let starts: Vec<(u8, u8)> = (0..2).map(|i| (image[at(18, 1) + i * 32 + 3], image[at(18, 1) + i * 32 + 4])).collect();
    {
        let mut d = m.0.lock().unwrap();
        let link = at(starts[0].0 as u16, starts[0].1 as usize);
        d[link..link + 2].copy_from_slice(&[starts[0].0, starts[0].1]);
        let link = at(starts[1].0 as u16, starts[1].1 as usize);
        d[link..link + 2].copy_from_slice(&[18, 19]);
        // Track 1's count.
        d[at(18, 0) + 4] = 3;
    }
    let mut fs = m.open(f);
    let e = |r: io::Result<()>| r.unwrap_err().to_string();
    assert_eq!(e(fs.read(&["LOOP"], &mut io::sink())), format!("the file is damaged at track {} sector {}", starts[0].0, starts[0].1));
    assert_eq!(e(fs.read(&["OUTSIDE"], &mut io::sink())), "the file is damaged at track 18 sector 19");
    let why = "the map of free blocks is damaged. Use validate to repair it";
    assert_eq!(e(fs.create(&["BIG"], 160_000, &mut io::repeat(1), &new(FileType::Prg))), why);
    // A disk DOS doesn't write to.
    m.0.lock().unwrap()[at(18, 0) + 2] = b'E';
    let mut fs = m.open(f);
    assert_eq!(fs.delete(&["LOOP"]).unwrap_err().kind(), io::ErrorKind::ReadOnlyFilesystem);
    assert_eq!(fs.list(&[]).unwrap().len(), 2);
    m.0.lock().unwrap()[at(18, 0) + 2] = b'A';
    let mut fs = m.open(f);
    fs.delete(&["OUTSIDE"]).unwrap();
    assert_eq!(fs.list(&[]).unwrap().len(), 1);
}

/// Unclosed files are only taken out of the directory.
#[test]
fn deletes_a_file_that_was_not_closed() {
    for (f, text) in FORMATS.iter().zip(REAL) {
        let m = stored(f, text);
        let mut fs = m.open(f);
        let free = fs.free_blocks().unwrap();
        fs.delete(&["UNFINISHED"]).unwrap();
        assert_eq!(fs.stat(&["UNFINISHED"]).unwrap_err().kind(), io::ErrorKind::NotFound);
        assert_eq!(fs.free_blocks().unwrap(), free);
        if f.groups > 0 {
            fs.delete(&["BIG RECORDS"]).unwrap();
            assert_eq!(fs.free_blocks().unwrap(), free + 228 + (f.groups > 1) as u64);
        }
        check(f, &m);
    }
}

/// Every file on a disk with its contents, and the directories'.
fn contents(fs: &mut Files, dir: &[&str]) -> Vec<(String, Vec<u8>)> {
    let mut v = Vec::new();
    for e in fs.list(dir).unwrap() {
        let path = [dir, &[&e.name]].concat();
        if e.kind == Kind::Dir {
            v.extend(contents(fs, &path));
        } else if cbm(&e).closed && cbm(&e).file_type != FileType::Partition {
            v.push((path.join("/"), read(fs, &path)));
        }
    }
    v
}

/// The offset of a sector in an image.
fn at(f: &Format, t: u8, s: u8) -> usize {
    Raw { image: &[], layout: f.layout().unwrap() }.at(t, s)
}

/// The offset of a file's entry in the directory on `track`.
fn entry_at(f: &Format, m: &Memory, track: u8, name: &str) -> usize {
    let image = m.bytes();
    let raw = Raw { image: &image, layout: f.layout().unwrap() };
    let entries = raw.directory(track).0;
    let e = entries.iter().find(|e| e[5..].starts_with(name.as_bytes()) && e[5 + name.len()] == PAD).unwrap();
    e.as_ptr() as usize - image.as_ptr() as usize
}

/// Makes a file one that wasn't closed.
fn unclose(f: &Format, m: &Memory, track: u8, name: &str) {
    let at = entry_at(f, m, track, name);
    m.0.lock().unwrap()[at + 2] &= 0x7F;
}

/// The track and sector a file starts at.
fn start(f: &Format, m: &Memory, track: u8, name: &str) -> (u8, u8) {
    let at = entry_at(f, m, track, name);
    let b = m.bytes();
    (b[at + 3], b[at + 4])
}

/// Changes the maps of free sectors, and nothing else.
fn spoil_maps(f: &Format, m: &Memory, with: impl Fn(u8) -> u8) {
    let spoil = |t: u8, s: u8, bytes: std::ops::Range<usize>| {
        let at = at(f, t, s);
        m.0.lock().unwrap()[at + bytes.start..at + bytes.end].iter_mut().for_each(|b| *b = with(*b));
    };
    match f.layout {
        commodore::D1541 => spoil(18, 0, 4..0x90),
        commodore::D1571 => {
            spoil(18, 0, 4..0x90);
            spoil(18, 0, 0xDD..0x100);
            spoil(53, 0, 0..0x69);
        }
        commodore::D1581 => (1..=2).for_each(|s| spoil(40, s, 16..0x100)),
        commodore::D2040 => spoil(18, 0, 4..0x90),
        commodore::D8050 | commodore::D8250 => {
            let image = m.bytes();
            let maps = Raw { image: &image, layout: f.layout().unwrap() }.own(39);
            maps[1..].iter().for_each(|&(t, s)| spoil(t, s, 6..0x100));
        }
        _ => {
            // Track 0's part isn't checked, because no file can be there.
            let image = m.bytes();
            let raw = Raw { image: &image, layout: f.layout().unwrap() };
            let own = raw.layout.tracks()[0].sectors as usize / 32 * 5;
            let maps = raw.own(76);
            maps[1..].iter().for_each(|&(t, s)| spoil(t, s, if t == 1 { 16 + own } else { 16 }..0x100));
        }
    }
}

/// The unclosed file goes and its blocks are free. Every other file stays.
#[test]
fn validates_disks_dos_wrote() {
    for (f, text) in FORMATS.iter().zip(REAL) {
        let m = stored(f, text);
        let mut fs = m.open(f);
        let (before, lost) = (contents(&mut fs, &[]), check(f, &m));
        // Some drives write the map only when they close a file.
        let as_used = [commodore::D1541, commodore::D1571, commodore::D2040];
        assert_eq!(lost > 0, as_used.contains(&f.layout), "{}", f.layout);
        let free = fs.free_blocks().unwrap();
        fs.validate().unwrap();
        assert_eq!(fs.stat(&["UNFINISHED"]).unwrap_err().kind(), io::ErrorKind::NotFound);
        assert_eq!((check(f, &m), fs.free_blocks().unwrap()), (0, free + lost as u64), "{}", f.layout);
        assert!(contents(&mut fs, &[]) == before, "{}", f.layout);
        // Again it changes nothing, and it makes the map from the files alone.
        let image = m.bytes();
        fs.validate().unwrap();
        assert!(m.bytes() == image);
        for with in [|_| 0, |_| 0xFF, |b: u8| b ^ 0x5A] {
            spoil_maps(f, &m, with);
            m.open(f).validate().unwrap();
            assert_eq!(check(f, &m), 0, "{}", f.layout);
            assert!(contents(&mut m.open(f), &[]) == before);
        }
    }
}

#[test]
fn validate_keeps_geos_files_and_directories() {
    for f in FORMATS {
        let m = blank(f, b"KEEP", *b"KE");
        let mut fs = m.open(f);
        for cvt in [RECORDS, SINGLE] {
            let (name, a) = convert::file(cvt).unwrap();
            create(&mut fs, &[&name], cvt, &fs::Attributes::Cbm(a));
        }
        let kind = if f.groups > 0 { rel(100) } else { new(FileType::Usr) };
        create(&mut fs, &["REL"], &bytes(60_000, 1), &kind);
        create(&mut fs, &["-----"], b"", &new(FileType::Del));
        create(&mut fs, &["OPEN"], &bytes(5_000, 2), &new(FileType::Seq));
        let dir = fs::Attributes::Cbm(Attributes::directory(120));
        if f.has_directories() {
            fs.mkdir(&["DIR"], &fs::Attributes::Cbm(Attributes::directory(400))).unwrap();
            fs.mkdir(&["DIR", "INNER"], &dir).unwrap();
            for name in ["F", "OPEN"] {
                create(&mut fs, &["DIR", "INNER", name], &bytes(9_000, 3), &rel(50));
            }
            // A partition that was never formatted as a directory.
            fs.mkdir(&["DATA"], &dir).unwrap();
            let first = at(f, start(f, &m, 40, "DATA").0, 0);
            m.0.lock().unwrap()[first..first + 120 * SECTOR].fill(0xE5);
        }
        let free = fs.free_blocks().unwrap();
        fs.delete(&["OPEN"]).unwrap();
        if f.has_directories() {
            fs.delete(&["DIR", "INNER", "OPEN"]).unwrap();
        }
        let want = m.bytes();
        create(&mut fs, &["OPEN"], &bytes(5_000, 2), &new(FileType::Seq));
        assert_eq!(fs.free_blocks().unwrap(), free);
        unclose(f, &m, f.track as u8, "OPEN");
        if f.has_directories() {
            create(&mut fs, &["DIR", "INNER", "OPEN"], &bytes(9_000, 3), &rel(50));
            unclose(f, &m, start(f, &m, start(f, &m, 40, "DIR").0, "INNER").0, "OPEN");
        }
        let mut fs = m.open(f);
        fs.validate().unwrap();
        // The maps are what they were before the files were written.
        let got = m.bytes();
        let mut maps = match f.layout {
            commodore::D1541 => vec![(18, 0)],
            commodore::D1571 => vec![(18, 0), (53, 0)],
            commodore::D1581 => vec![(40, 1), (40, 2)],
            _ => Raw { image: &got, layout: f.layout().unwrap() }.own(f.track as u8),
        };
        if f.has_directories() {
            let outer = start(f, &m, 40, "DIR").0;
            let inner = start(f, &m, outer, "INNER").0;
            maps.extend([(outer, 1), (outer, 2), (inner, 1), (inner, 2)]);
        }
        for (t, s) in maps {
            let at = at(f, t, s);
            assert!(got[at..at + SECTOR] == want[at..at + SECTOR], "{} track {t} sector {s}", f.layout);
        }
        assert!(!names_in(&mut fs, &[]).contains(&"OPEN".to_string()));
        if f.has_directories() {
            assert_eq!(names_in(&mut fs, &["DIR", "INNER"]), ["F"]);
            assert_eq!(read(&mut fs, &["DIR", "INNER", "F"]), bytes(9_000, 3));
        } else {
            // `check` doesn't count the DEL file's block.
            assert_eq!(check(f, &m), 1);
        }
    }
}

fn names_in(fs: &mut Files, dir: &[&str]) -> Vec<String> {
    fs.list(dir).unwrap().into_iter().map(|e| e.name).collect()
}

/// GEOS's border sector is in no directory. It has the entries of files moved
/// off the disk's own pages.
#[test]
fn validate_keeps_geos_files_in_the_border() {
    for f in serial() {
        let m = blank(f, b"GEOS", *b"GE");
        let mut fs = m.open(f);
        let (name, a) = convert::file(RECORDS).unwrap();
        create(&mut fs, &[&name], RECORDS, &fs::Attributes::Cbm(a));
        create(&mut fs, &["PLAIN"], &bytes(1_000, 1), &new(FileType::Prg));
        // As GEOS makes a disk its own, with a sector that is marked used. This one
        // was a file's.
        create(&mut fs, &["BORDER"], b"", &new(FileType::Prg));
        let track = f.track as u8;
        let border = start(f, &m, track, "BORDER");
        let (file, own) = (entry_at(f, &m, track, &name), entry_at(f, &m, track, "BORDER"));
        {
            let mut d = m.0.lock().unwrap();
            let header = at(f, track, 0);
            d[header + 0xAB..header + 0xAD].copy_from_slice(&[border.0, border.1]);
            d[header + 0xAD..header + 0xBD].copy_from_slice(b"GEOS format V1.0");
            let entry = d[file + 2..file + 32].to_vec();
            let b = at(f, border.0, border.1);
            d[b..b + SECTOR].fill(0);
            d[b + 1] = 0xFF;
            d[b + 2..b + 32].copy_from_slice(&entry);
            d[file + 2] = 0;
            d[own + 2] = 0;
        }
        let before = m.bytes();
        let mut fs = m.open(f);
        assert_eq!(names_in(&mut fs, &[]), ["PLAIN"]);
        fs.validate().unwrap();
        assert!(m.bytes() == before, "{}", f.layout);
    }
}

#[test]
fn validate_changes_nothing_on_a_damaged_disk() {
    for f in FORMATS {
        let m = blank(f, b"DAMAGED", *b"DA");
        let mut fs = m.open(f);
        create(&mut fs, &["OPEN"], &bytes(2_000, 1), &new(FileType::Seq));
        unclose(f, &m, f.track as u8, "OPEN");
        create(&mut fs, &["GOOD"], &bytes(2_000, 1), &new(FileType::Seq));
        let dir: &[&str] = if f.has_directories() { &["DIR"] } else { &[] };
        if f.has_directories() {
            fs.mkdir(dir, &fs::Attributes::Cbm(Attributes::directory(120))).unwrap();
        }
        let path = [dir, &["BAD"]].concat();
        create(&mut fs, &path, &bytes(2_000, 1), &new(FileType::Seq));
        let track = if f.has_directories() { start(f, &m, 40, "DIR").0 } else { f.track as u8 };
        let start = start(f, &m, track, "BAD");
        let first = at(f, start.0, start.1);
        m.0.lock().unwrap()[first..first + 2].copy_from_slice(&[200, 3]);
        let before = m.bytes();
        let (file, e) = m.open(f).validate().unwrap_err();
        assert_eq!((file.iter().map(String::as_str).collect::<Vec<_>>(), e.to_string()), (path, "the file is damaged at track 200 sector 3".to_string()));
        assert!(m.bytes() == before, "{}", f.layout);
    }
}

/// The files' chains loop, and `INTO` runs into `LOOP`. Each sector is freed only
/// when the last file that has it is deleted.
#[test]
fn deletes_and_validates_files_that_loop() {
    for f in FORMATS {
        let m = blank(f, b"LOOPS", *b"LO");
        let mut fs = m.open(f);
        let empty = fs.free_blocks().unwrap();
        create(&mut fs, &["LOOP"], &bytes(2_000, 1), &new(FileType::Seq));
        create(&mut fs, &["INTO"], &bytes(2_000, 2), &new(FileType::Seq));
        create(&mut fs, &["GOOD"], &bytes(2_000, 3), &new(FileType::Seq));
        let free = fs.free_blocks().unwrap();
        let chain = |name: &str| Raw { image: &m.bytes(), layout: f.layout().unwrap() }.chain(start(f, &m, f.track as u8, name).0, start(f, &m, f.track as u8, name).1);
        let (looped, into) = (chain("LOOP"), chain("INTO"));
        assert_eq!((looped.len(), into.len()), (8, 8));
        let link = |from: (u8, u8), to: (u8, u8)| m.0.lock().unwrap()[at(f, from.0, from.1)..][..2].copy_from_slice(&[to.0, to.1]);
        link(looped[7], looped[4]);
        link(into[1], looped[2]);
        let good = read(&mut m.open(f), &["GOOD"]);

        let mut fs = m.open(f);
        fs.validate().unwrap();
        // The six sectors `INTO` no longer reaches.
        assert_eq!(fs.free_blocks().unwrap(), free + 6);
        fs.delete(&["LOOP"]).unwrap();
        // The two `INTO` doesn't run into.
        assert_eq!(fs.free_blocks().unwrap(), free + 8);
        fs.delete(&["INTO"]).unwrap();
        assert_eq!(fs.free_blocks().unwrap(), free + 16);
        assert_eq!(read(&mut fs, &["GOOD"]), good);
        fs.delete(&["GOOD"]).unwrap();
        assert_eq!(fs.free_blocks().unwrap(), empty);
    }
}

/// A file that loops is replaced by `create` and `rename`.
#[test]
fn replaces_files_that_loop() {
    for f in FORMATS {
        let m = blank(f, b"LOOPS", *b"LO");
        let mut fs = m.open(f);
        let empty = fs.free_blocks().unwrap();
        for name in ["A", "B", "C"] {
            create(&mut fs, &[name], &bytes(1_000, 1), &new(FileType::Seq));
        }
        for name in ["A", "B"] {
            let (t, s) = start(f, &m, f.track as u8, name);
            m.0.lock().unwrap()[at(f, t, s)..][..2].copy_from_slice(&[t, s]);
        }
        let mut fs = m.open(f);
        create(&mut fs, &["A"], &bytes(1_000, 2), &new(FileType::Seq));
        fs.rename(&["C"], &["B"]).unwrap();
        fs.validate().unwrap();
        fs.delete_all(&[vec!["A"], vec!["B"]]).unwrap();
        assert_eq!(fs.free_blocks().unwrap(), empty);
    }
}

/// Files on tracks 36 to 40 can be read. New ones use only the tracks the map has.
#[test]
fn a_40_track_d64() {
    let f = &FORMATS[0];
    let m = blank(f, b"FORTY", *b"40");
    create(&mut m.open(f), &["LOW"], &bytes(1_000, 1), &new(FileType::Prg));
    let mut image = m.bytes();
    let layout = commodore::d1541_40();
    image.resize(layout.bytes() as usize, 0);
    let m = Memory(Arc::new(Mutex::new(image)));
    let mut fs = m.open(f);
    let free = fs.free_blocks().unwrap();
    assert_eq!(free, 664 - 4);
    // A file of a DOS that uses the tracks after 35.
    let data = bytes(85 * 254, 2);
    create(&mut fs, &["HIGH"], b"x", &new(FileType::Prg));
    let entry = entry_at(f, &m, 18, "HIGH");
    {
        let mut d = m.0.lock().unwrap();
        d[entry + 3..entry + 5].copy_from_slice(&[36, 0]);
        for (i, b) in data.chunks(254).enumerate() {
            let next = i + 1;
            let link = if next == 85 { [0, 0xFF] } else { [36 + (next / 17) as u8, (next % 17) as u8] };
            let sector = 174_848 + i * SECTOR;
            d[sector..sector + 2].copy_from_slice(&link);
            d[sector + 2..sector + SECTOR].copy_from_slice(b);
        }
    }
    let mut fs = m.open(f);
    assert_eq!(read(&mut fs, &["HIGH"]), data);

    fs.validate().unwrap();
    assert_eq!(fs.free_blocks().unwrap(), free);
    assert_eq!(read(&mut fs, &["HIGH"]), data);
    let e = fs.create(&["BIG"], (free + 1) * 254, &mut io::repeat(1), &new(FileType::Seq)).unwrap_err();
    assert_eq!(e.to_string(), "the volume is full");
    fs.create(&["BIG"], free * 254, &mut io::repeat(1), &new(FileType::Seq)).unwrap();
    assert_eq!(read(&mut fs, &["HIGH"]), data);
    // Its sectors aren't in the map, so deleting it frees none.
    fs.delete(&["HIGH"]).unwrap();
    assert_eq!(fs.free_blocks().unwrap(), 0);
}

/// Writes the disks that `test/vice.py check` has each drive check.
#[test]
fn disks_for_the_drives_to_check() {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp");
    std::fs::create_dir_all(&dir).unwrap();
    for (f, extension) in FORMATS.iter().zip(["d64", "d71", "d81", "d67", "d80", "d82", "d90", "d90"]) {
        let m = blank(f, b"WRITTEN", *b"WR");
        let mut fs = m.open(f);
        create(&mut fs, &["EMPTY"], b"", &new(FileType::Seq));
        create(&mut fs, &["SHORT"], &bytes(100, 1), &new(FileType::Prg));
        create(&mut fs, &["LONG"], &bytes(20_000, 2), &new(FileType::Seq));
        create(&mut fs, &["GONE"], &bytes(9_000, 3), &new(FileType::Seq));
        if f.groups > 0 {
            create(&mut fs, &["RECORDS"], &records(100, 900, 1..=900), &rel(100));
        }
        create(&mut fs, &["LONG"], &bytes(5_000, 4), &new(FileType::Usr));
        create(&mut fs, &["FULL SECTORS"], &bytes(508, 6), &new(FileType::Seq));
        fs.delete(&["GONE"]).unwrap();
        fs.rename(&["SHORT"], &["RENAMED"]).unwrap();
        if f.groups > 1 {
            // More than the 6 side sectors of one group.
            create(&mut fs, &["MANY RECORDS"], &records(254, 1000, 1..=1000), &rel(254));
        }
        if f.has_directories() {
            fs.mkdir(&["PART"], &fs::Attributes::Cbm(Attributes::directory(200))).unwrap();
            create(&mut fs, &["PART", "INSIDE"], &bytes(3_000, 5), &new(FileType::Prg));
        }
        assert_eq!(check(f, &m), 0);
        std::fs::write(dir.join(format!("written-{}.{extension}", f.layout)), m.bytes()).unwrap();
    }
}

/// Each pattern selects the names a 1541, 1571 and 1581 selected in VICE.
#[test]
fn patterns_select_what_a_drive_does() {
    let text = include_str!("testdata/patterns.txt");
    let names: Vec<[u8; 16]> = text
        .lines()
        .take_while(|l| !l.contains('|'))
        .map(|l| std::array::from_fn(|i| u8::from_str_radix(&l[i * 2..i * 2 + 2], 16).unwrap()))
        .collect();
    let mut patterns = 0;
    for line in text.lines().skip(names.len()) {
        let fields: Vec<&str> = line.split('|').collect();
        let [typed, d1541, d1571, d1581] = fields[..] else { panic!("{line}") };
        for (drive, want, is_1581) in [("1541", d1541, false), ("1571", d1571, false), ("1581", d1581, true)] {
            let places = (1..=names.len()).filter(|&n| names::selects(typed, &names[n - 1], is_1581));
            // A drive stops at the first for a name without either character.
            let most = if names::is_pattern(typed) { names.len() } else { 1 };
            let got: Vec<String> = places.take(most).map(|n| n.to_string()).collect();
            assert_eq!(got.join(","), want, "{typed} on a {drive}");
        }
        patterns += 1;
    }
    assert_eq!((names.len(), patterns), (32, 68));
}

#[test]
fn a_pattern_selects_files_in_the_disks_order() {
    for f in [&FORMATS[0], &FORMATS[2]] {
        let m = blank(f, b"SELECT", *b"SE");
        let mut fs = m.open(f);
        for name in ["BOOT", "ZZZ", "BLOCK", "B\u{C1}T"] {
            create(&mut fs, &[name], b"x", &new(FileType::Prg));
        }
        for cvt in [RECORDS, SINGLE] {
            let (name, a) = convert::file(cvt).unwrap();
            create(&mut fs, &[&name], cvt, &fs::Attributes::Cbm(a));
        }
        let select = |pattern: &str| {
            let found = fs.select(&[], pattern).map_err(|e| e.to_string())?;
            Ok::<_, String>(found.into_iter().map(|e| e.name).collect::<Vec<_>>())
        };
        assert_eq!(select("b*").unwrap(), ["BOOT", "BLOCK", "B\u{C1}T"]);
        assert_eq!(select("b♠?").unwrap(), ["B\u{C1}T"]);
        assert_eq!(select("x*").unwrap(), Vec::<String>::new());
        // The name GEOS displays, when no name is what a C64 displays.
        assert_eq!(select("sing*").unwrap(), ["single"]);
        assert_eq!(select("Rec*").unwrap(), ["Records Test"]);
        assert_eq!(select("a,b*").unwrap_err(), "names can't contain , = or :");
    }
}

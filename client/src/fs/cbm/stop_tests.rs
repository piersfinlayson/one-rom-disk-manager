//! The order a change writes a disk's sectors in, and a change that stops half way.

use super::*;

/// A disk that fails once some sectors have been written, as when the drive loses its power.
/// The sectors in a request aren't written in the order of their numbers.
#[derive(Clone)]
struct Stopping {
    memory: Memory,
    layout: Layout,
    left: usize,
    written: Arc<Mutex<Vec<(u8, u8)>>>,
    /// The sectors that aren't damaged when they are the one being written.
    whole: BTreeSet<(u8, u8)>,
}

impl Backend for Stopping {
    fn source(&self) -> String {
        self.memory.source()
    }

    fn sector_size(&self) -> usize {
        SECTOR
    }

    fn sector_count(&self) -> u64 {
        self.memory.sector_count()
    }

    fn max_sectors(&self) -> u32 {
        self.memory.max_sectors()
    }

    fn layout(&self) -> Option<Layout> {
        Some(self.layout.clone())
    }

    fn read(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()> {
        self.memory.read(lba, buf)
    }

    fn write(&mut self, lba: u64, buf: &[u8]) -> io::Result<()> {
        for (n, sector) in (lba..).zip(buf.chunks(SECTOR)).collect::<Vec<_>>().into_iter().rev() {
            let (track, s) = self.layout.find(n).unwrap();
            let place = (track.number as u8, s as u8);
            if self.left == 0 {
                if !self.whole.contains(&place) {
                    self.memory.write(n, &[0x55; SECTOR])?;
                }
                return Err(io::Error::other("no power"));
            }
            self.left -= 1;
            self.memory.write(n, sector)?;
            self.written.lock().unwrap().push(place);
        }
        Ok(())
    }

    fn ended(&self) -> Arc<Ended> {
        self.memory.ended()
    }
}

/// The header, map and directory of a disk.
struct Own {
    map: BTreeSet<(u8, u8)>,
    directory: BTreeSet<(u8, u8)>,
    free: BTreeSet<(u8, u8)>,
}

fn own(f: &Format, image: &[u8]) -> Own {
    let raw = Raw { image, layout: f.layout().unwrap() };
    let track = f.track as u8;
    let mut map: BTreeSet<_> = raw.own(track).into_iter().collect();
    if raw.layout.kind == commodore::D1571 {
        map.insert((53, 0));
    }
    let last = raw.layout.tracks().last().unwrap().number as u8;
    Own { map, directory: raw.directory(track).1.into_iter().collect(), free: raw.free(track, 1..=last) }
}

type Change = (&'static str, fn(&mut Files) -> io::Result<()>);

fn put(fs: &mut Files, name: &str, blocks: usize, a: fs::Attributes) -> io::Result<()> {
    let data = bytes(blocks * 254 - 7, 99);
    fs.create(&[name], data.len() as u64, &mut &data[..], &a)
}

/// The changes that a disk can have. A hard disk's DOS doesn't have REL files.
fn changes(f: &Format) -> impl Iterator<Item = Change> {
    let no_rel = f.groups == 0;
    CHANGES.into_iter().filter(move |c| !(no_rel && c.0 == "a new REL file"))
}

const CHANGES: [Change; 7] = [
    ("a new file", |fs| put(fs, "NEW", 45, new(FileType::Prg))),
    ("a file over another", |fs| put(fs, "OLD", 45, new(FileType::Seq))),
    ("a new REL file", |fs| put(fs, "NEW", 45, rel(100))),
    ("a new GEOS file", |fs| {
        let (_, a) = convert::file(RECORDS).unwrap();
        fs.create(&["NEW"], RECORDS.len() as u64, &mut &RECORDS[..], &fs::Attributes::Cbm(a))
    }),
    ("a file renamed to another", |fs| fs.rename(&["KEPT 2"], &["OLD"])),
    ("a deleted file", |fs| fs.delete(&["OLD"])),
    ("deleted files", |fs| fs.delete_all(&[vec!["OLD"], vec!["KEPT 4"], vec!["KEPT 1"]]).map_err(|(_, e)| e)),
];

/// A disk with files, and free sectors between theirs. The directory's sector has room for one
/// more entry if there is `room`.
fn fragmented(f: &Format, room: bool) -> Memory {
    let m = blank(f, b"STOPS", *b"ST");
    let mut fs = m.open(FORMATS.iter().find(|x| x.layout == f.layout).unwrap());
    let sizes = [("GONE 1", 7), ("KEPT 1", 9), ("GONE 2", 12), ("KEPT 2", 30), ("GONE 3", 5), ("KEPT 3", 4), ("OLD", 25), ("KEPT 4", 3)];
    for (n, (name, blocks)) in sizes.into_iter().enumerate() {
        create(&mut fs, &[name], &bytes(blocks * 254, n as u32), &new(FileType::Prg));
    }
    for name in ["GONE 1", "GONE 2", "GONE 3"] {
        fs.delete(&[name]).unwrap();
    }
    if !room {
        for name in ["KEPT 5", "KEPT 6", "KEPT 7"] {
            create(&mut fs, &[name], b"small", &new(FileType::Seq));
        }
    }
    m
}

/// Every file's contents, by name.
fn files_on(f: &'static Format, m: &Memory) -> BTreeMap<String, Vec<u8>> {
    let mut fs = m.open(f);
    let names: Vec<String> = fs.list(&[]).unwrap().into_iter().map(|e| e.name).collect();
    names.into_iter().map(|n| (n.clone(), read(&mut fs, &[&n]))).collect()
}

/// Makes `change` on a copy of `image` in a drive that stops after `left` sectors. Returns the
/// disk after it, and the sectors in the order they were written.
fn make(f: &'static Format, image: &[u8], change: Change, left: usize) -> (Memory, Vec<(u8, u8)>, io::Result<()>) {
    let m = Memory(Arc::new(Mutex::new(image.to_vec())));
    let own = own(f, image);
    let written = Arc::default();
    let drive = Stopping {
        memory: m.clone(),
        layout: f.layout().unwrap(),
        left,
        written: Arc::clone(&written),
        whole: own.map.union(&own.directory).copied().collect(),
    };
    let layout = f.layout().unwrap();
    let dev = Device::new(Arc::new(Disk::new(Box::new(drive))), 0, image.len() as u64, SECTOR, 0);
    let r = files::open(dev, f, layout).and_then(|mut fs| change.1(&mut fs));
    let written = written.lock().unwrap().clone();
    (m, written, r)
}

/// Every sector of new data is one that was free, and is written once, before the map. The map
/// is written before the directory, and once more after it when sectors became free.
#[test]
fn the_data_then_the_map_then_the_directory() {
    for f in FORMATS {
        for room in [true, false] {
            let image = fragmented(f, room).bytes();
            let before = own(f, &image);
            for change in changes(f) {
                let about = format!("{} {}, room {room}", f.layout, change.0);
                let (m, written, r) = make(f, &image, change, usize::MAX);
                r.unwrap();
                assert_eq!(check(f, &m), 0, "{about}");
                let is_own = |p: &(u8, u8)| before.map.contains(p) || before.directory.contains(p);
                let end = written.iter().position(is_own).unwrap();
                let (data, rest) = written.split_at(end);
                assert!(data.iter().all(|p| before.free.contains(p)), "{about}: {data:?}");
                assert_eq!(data.iter().collect::<BTreeSet<_>>().len(), data.len(), "{about}: each once");
                assert!(rest.iter().all(is_own), "{about}: {rest:?}");
                let mut order: Vec<&str> = Vec::new();
                for p in rest {
                    let part = if before.map.contains(p) { "map" } else { "directory" };
                    if order.last() != Some(&part) {
                        order.push(part);
                    }
                }
                let want: &[&str] = match change.0 {
                    "a file over another" => &["map", "directory", "map"],
                    "a file renamed to another" | "a deleted file" | "deleted files" => &["directory", "map"],
                    _ => &["map", "directory"],
                };
                assert_eq!(order, want, "{about}");
            }
        }
    }
}

/// The disk loses its power after each sector in turn. Every file that the change isn't about
/// is the same, the one it is about is the old one or the new one, and no file's sector is
/// marked free.
#[test]
fn a_change_that_stops_leaves_every_file() {
    for f in FORMATS {
        let image = fragmented(f, true).bytes();
        let start = Memory(Arc::new(Mutex::new(image.clone())));
        let old = files_on(f, &start);
        for change in changes(f) {
            let (m, written, r) = make(f, &image, change, usize::MAX);
            r.unwrap();
            let new = files_on(f, &m);
            for left in 0..written.len() {
                let about = format!("{} {}, {left} of {} written", f.layout, change.0, written.len());
                let (m, _, r) = make(f, &image, change, left);
                r.expect_err(&about);
                check(f, &m);
                let now = files_on(f, &m);
                for (name, data) in &now {
                    assert!(old.get(name) == Some(data) || new.get(name) == Some(data), "{about}: {name}");
                }
                for name in old.keys().filter(|n| new.contains_key(*n)) {
                    assert!(now.contains_key(name), "{about}: {name} isn't there");
                }
            }
        }
    }
}

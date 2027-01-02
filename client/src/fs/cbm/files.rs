//! The files on a CBM DOS disk.
//!
//! A file is a chain of sectors. Each starts with the track and sector of the
//! next. The last has 0 and the index of its last byte. A REL file also has a
//! chain of side sectors with the places of its data, and a GEOS file a sector
//! with its icon and, for a file of records, one with the start of each record's
//! chain.
//!
//! A change writes the new data, the map of free sectors with it marked used,
//! the one directory sector with the file's entry, then the map again without
//! what the entry no longer uses. One that is stopped leaves every file intact,
//! and can leave sectors marked used that no file has. The sectors of the new
//! data on the same track are written together, in any order, when the drive is
//! quicker that way.
//!
//! New files use the sectors DOS would use, so that they load at the same speed.

use std::collections::{BTreeMap, BTreeSet, HashSet, btree_map};
use std::io::{self, Read, Write};
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use crate::fs::Damaged;
use chrono::NaiveDate;
use crate::image;
use super::{
    Area, Attributes, COUNTS_1571, FileType, Format, Geos, HEAD_MAPS, MAP_1541, MAP_1581, MAP_1581_TRACKS,
    MAP_8050, MAP_8050_TRACK, MAP_8050_TRACKS, MAP_HARD_DISK, MAP_PLACE, MapKind, SIDE,
};
use super::listing::{self, Line};
use super::{convert, err, free, names, pc};
use crate::backend::Fault;
use crate::fs::options::Typed;
use crate::fs::pc::{Contents, Form, Incoming, PcFile, To, ToPc, lower};
use crate::fs::{
    self, BadBlocks, DateStamp, Device, Directories, Entry, Filesystem, Kind, NewBlocks, Patterns, Rules, Unit, Volume, WithAdvice,
    WrongPath,
};
pub use crate::fs::{Only, PathError, Place, SourceError};
use crate::layout::Layout;
use crate::stop;

/// Bytes in a directory entry.
pub const ENTRY: usize = 32;

/// Offsets in a directory entry. The first two bytes are the sector's link in a
/// sector's first entry, and unused in the others.
const TYPE: usize = 2;
const START: usize = 3;
pub const NAME: Range<usize> = 5..21;
/// A REL file's first side sector, or a GEOS file's icon.
const SECOND: usize = 0x15;
const RECORD_LENGTH: usize = 0x17;
/// 1 for a GEOS file of records.
const STRUCTURE: usize = 0x17;
const GEOS_TYPE: usize = 0x18;
const DATE: Range<usize> = 0x19..0x1E;
const BLOCKS: usize = 0x1E;

/// Bits of the type.
const CLOSED: u8 = 0x80;
const LOCKED: u8 = 0x40;

/// Bytes of a sector after its link.
const DATA: usize = convert::BLOCK;

/// The places of data in a side sector, and the side sectors in a group.
const PLACES: usize = 120;
const GROUP: usize = 6;
/// The byte in a super side sector in the place of its number.
const SUPER: u8 = 0xFE;

/// The fewest sectors in a partition that can have a directory, and the number
/// they are a multiple of.
const SMALLEST_DIRECTORY: u16 = 120;
const DIRECTORY_STEP: u16 = 40;

/// Whether a partition of this size can have a directory.
pub fn is_directory_size(blocks: u16) -> bool {
    blocks >= SMALLEST_DIRECTORY && blocks.is_multiple_of(DIRECTORY_STEP)
}

fn place(b: &[u8]) -> Place {
    (b[0] as u16, b[1] as u16)
}

fn put(b: &mut [u8], at: usize, p: Place) {
    b[at] = p.0 as u8;
    b[at + 1] = p.1 as u8;
}

fn le16(b: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([b[at], b[at + 1]])
}

pub fn attributes(e: &[u8; ENTRY]) -> Attributes {
    let file_type = FileType::of(e[TYPE]);
    let geos = matches!(file_type, FileType::Seq | FileType::Prg | FileType::Usr)
        && e[STRUCTURE] <= 1
        && e[GEOS_TYPE] != 0
        && e[SECOND] != 0;
    Attributes {
        file_type,
        locked: e[TYPE] & LOCKED != 0,
        closed: e[TYPE] & CLOSED != 0,
        blocks: le16(e, BLOCKS),
        record_length: if file_type == FileType::Rel { e[RECORD_LENGTH] } else { 0 },
        geos: geos.then(|| Geos { date: e[DATE].try_into().expect("5 bytes") }),
    }
}

/// An entry in a directory.
struct Slot {
    /// The directory sector, and the entry's offset in it.
    sector: Place,
    at: usize,
    entry: [u8; ENTRY],
}

impl Slot {
    fn attributes(&self) -> Attributes {
        attributes(&self.entry)
    }

    fn name(&self) -> String {
        names::text(names::unpadded(&self.entry[NAME]))
    }

    fn start(&self) -> Place {
        place(&self.entry[START..])
    }

    /// The area of a partition. None for one that can't have a directory.
    fn area(&self) -> Option<Area> {
        let a = self.attributes();
        let (track, sector) = self.start();
        let usable = a.file_type == FileType::Partition
            && sector == 0
            && is_directory_size(a.blocks);
        usable.then(|| Area { track, first: track, last: track + a.blocks / DIRECTORY_STEP - 1 })
    }

    fn to_entry(&self) -> Entry {
        let attributes = self.attributes();
        let dir = self.area().is_some();
        Entry {
            name: self.name(),
            kind: if dir { Kind::Dir } else { Kind::File },
            size: if dir { 0 } else { attributes.blocks as u64 * DATA as u64 },
            attributes: fs::Attributes::Cbm(attributes),
        }
    }
}

/// The map of free sectors of an area, changed in memory until `flush`.
struct Map<'a> {
    fs: &'a Files,
    area: Area,
    /// The sectors of the map, in order.
    places: Vec<Place>,
    sectors: BTreeMap<Place, Vec<u8>>,
    changed: BTreeSet<Place>,
}

/// Where the count and bits are for a track, or for one head of a hard disk's.
struct TrackMap {
    count: (Place, usize),
    bits: (Place, usize),
    /// Bytes of bits.
    size: usize,
}

impl Map<'_> {
    fn place(&self, track: u16, head: u16) -> TrackMap {
        // The count, then its bits.
        let together = |s: Place, at: usize, size: usize| TrackMap { count: (s, at), bits: (s, at + 1), size };
        match self.fs.format.map {
            MapKind::D1581 => {
                let (sector, i) = ((track - 1) / MAP_1581_TRACKS, (track - 1) % MAP_1581_TRACKS);
                together(self.places[sector as usize], MAP_1581 + i as usize * 6, 5)
            }
            MapKind::D8050(_) => {
                let (sector, i) = ((track - 1) / MAP_8050_TRACKS, (track - 1) % MAP_8050_TRACKS);
                together(self.places[sector as usize], MAP_8050 + i as usize * 5, 4)
            }
            MapKind::HardDisk => {
                let n = track * self.fs.heads + head;
                together(self.places[(n / HEAD_MAPS) as usize], MAP_HARD_DISK + (n % HEAD_MAPS) as usize * 5, 4)
            }
            MapKind::Header if track <= SIDE => together(self.places[0], MAP_1541 + (track - 1) as usize * 4, 3),
            MapKind::Header => {
                let i = (track - 1 - SIDE) as usize;
                TrackMap { count: (self.places[0], COUNTS_1571 + i), bits: (self.places[1], i * 3), size: 3 }
            }
        }
    }

    fn is_used(&self, (track, sector): Place) -> bool {
        let sectors = self.fs.head_sectors(track);
        self.bits(track, sector / sectors) & 1 << (sector % sectors) == 0
    }

    /// The free sectors of the track under one head.
    fn head_count(&self, track: u16, head: u16) -> u8 {
        let (s, at) = self.place(track, head).count;
        self.sectors[&s][at]
    }

    fn count(&self, track: u16) -> u16 {
        (0..self.fs.heads).map(|h| self.head_count(track, h) as u16).sum()
    }

    /// A bit set for each free sector of the track under one head.
    fn bits(&self, track: u16, head: u16) -> u64 {
        let p = self.place(track, head);
        let mut b = [0; 8];
        b[..p.size].copy_from_slice(&self.sectors[&p.bits.0][p.bits.1..][..p.size]);
        u64::from_le_bytes(b) & free(self.fs.head_sectors(track) as u32, 0)
    }

    fn set(&mut self, track: u16, head: u16, bits: u64) {
        let p = self.place(track, head);
        let count = bits.count_ones() as u8;
        self.sectors.get_mut(&p.count.0).expect("a map sector")[p.count.1] = count;
        self.sectors.get_mut(&p.bits.0).expect("a map sector")[p.bits.1..][..p.size]
            .copy_from_slice(&bits.to_le_bytes()[..p.size]);
        self.changed.extend([p.count.0, p.bits.0]);
    }

    /// Marks the first free sector under a head from `from` used, or the first of
    /// all if there are none after it. None if there are none.
    fn take(&mut self, track: u16, head: u16, from: u16) -> io::Result<Option<Place>> {
        let bits = self.bits(track, head);
        if bits.count_ones() != self.head_count(track, head) as u32 {
            return Err(err(
                io::ErrorKind::InvalidData,
                "the map of free blocks is damaged. Use validate to repair it",
            ));
        }
        if bits == 0 {
            return Ok(None);
        }
        let after = bits >> from << from;
        let sector = if after != 0 { after } else { bits }.trailing_zeros() as u16;
        self.set(track, head, bits & !(1 << sector));
        Ok(Some((track, head * self.fs.head_sectors(track) + sector)))
    }

    /// The sector `step` after `sector` under a head, as DOS counts it.
    fn step(&self, track: u16, sector: u16, step: u16) -> u16 {
        let sectors = self.fs.head_sectors(track);
        match sector + step {
            s if s < sectors => s,
            s if s == sectors => 0,
            s => s - sectors - 1,
        }
    }

    /// Marks used and returns the sector DOS would use for a file's first data.
    fn first(&mut self) -> io::Result<Place> {
        let a = self.area;
        if self.fs.is_hard_disk() {
            let below = self.fs.below.fetch_xor(true, Ordering::Relaxed);
            return self.next((if below { a.track - 1 } else { a.track + 1 }, 0));
        }
        for d in 1..=a.last - a.first {
            for track in [a.track.checked_sub(d), Some(a.track + d)].into_iter().flatten() {
                if a.contains(track) && self.count(track) > 0 {
                    return self.take(track, 0, 0).map(|p| p.expect("the track has a free sector"));
                }
            }
        }
        Err(full())
    }

    /// The same for the data after that at `last`. The tracks are searched away
    /// from the directory, then from it to the disk's other end, then from it
    /// to the first. A hard disk's heads are searched on each track, and its
    /// directory's track last.
    fn next(&mut self, last: Place) -> io::Result<Place> {
        self.after(last, self.fs.format.steps.0)
    }

    fn after(&mut self, last: Place, step: u16) -> io::Result<Place> {
        let a = self.area;
        let (head, sector) = (last.1 / self.fs.head_sectors(last.0), last.1 % self.fs.head_sectors(last.0));
        // Files on a hard disk can use its directory's track.
        let shared = self.fs.is_hard_disk().then_some((a.track, 0, 0));
        let here = shared.filter(|_| last.0 == a.track).map(|(t, ..)| (t, head, sector));
        let below: Vec<u16> = (a.first..a.track).rev().collect();
        let above: Vec<u16> = (a.track + 1..=a.last).collect();
        let (own, other) = if last.0 < a.track { (below, above) } else { (above, below) };
        let on = own.iter().filter(|&&t| if last.0 < a.track { t <= last.0 } else { t >= last.0 });
        let again = other.iter().chain(&own).map(|&t| (t, head, 0));
        let tracks = here.into_iter().chain(on.map(|&t| (t, head, sector))).chain(again).chain(shared);
        let track = tracks.into_iter().find(|&(t, ..)| self.count(t) > 0);
        let (track, head, sector) = track.ok_or_else(full)?;
        let heads = self.fs.heads;
        let head = (head..head + heads).map(|h| h % heads).find(|&h| self.head_count(track, h) > 0);
        let from = self.step(track, sector, step);
        self.take(track, head.expect("a head with a free sector"), from).map(|p| p.expect("a free sector"))
    }

    /// Marks used and returns the sector for more of the directory after `last`.
    fn next_directory(&mut self, last: Place) -> io::Result<Place> {
        let step = self.fs.format.steps.1;
        if self.fs.is_hard_disk() {
            return self.after(last, step);
        }
        let from = self.step(last.0, last.1, step);
        let p = if last.0 == self.area.track { self.take(last.0, 0, from)? } else { None };
        p.ok_or_else(|| err(io::ErrorKind::StorageFull, "the directory is full"))
    }

    /// Marks `count` sectors for a file used and returns them in order.
    fn file(&mut self, count: usize) -> io::Result<Vec<Place>> {
        let mut v: Vec<Place> = Vec::with_capacity(count);
        for _ in 0..count {
            let p = match v.last() {
                Some(&last) => self.next(last)?,
                None => self.first()?,
            };
            v.push(p);
        }
        Ok(v)
    }

    fn release(&mut self, places: &[Place]) {
        for &(track, sector) in places {
            if self.area.contains(track) {
                let (head, sector) = (sector / self.fs.head_sectors(track), sector % self.fs.head_sectors(track));
                self.set(track, head, self.bits(track, head) | 1 << sector);
            }
        }
    }

    /// Writes the map's changed sectors.
    fn flush(&mut self) -> io::Result<()> {
        let changed = std::mem::take(&mut self.changed).into_iter();
        let sectors = changed.map(|p| Ok((self.fs.block(p)?, self.sectors[&p].clone()))).collect::<io::Result<_>>()?;
        self.fs.dev.write_blocks(&sectors)
    }
}

fn full() -> io::Error {
    err(io::ErrorKind::StorageFull, "the volume is full")
}

fn in_a_loop((track, sector): Place) -> io::Error {
    Damaged::file(Some(format!("track {track} sector {sector}")))
}

fn is_a_directory() -> io::Error {
    err(io::ErrorKind::IsADirectory, "is a directory")
}

/// The error for a partition without a directory.
pub const NOT_A_FILE: &str = "not a file or directory";

/// The error for a partition where a file is required.
fn partition(slot: &Slot) -> io::Error {
    match slot.area() {
        Some(_) => is_a_directory(),
        None => err(io::ErrorKind::InvalidData, NOT_A_FILE),
    }
}

/// The contents of a new file, in the order their sectors are written.
struct Part {
    places: Vec<Place>,
    /// Bytes in the last sector.
    last: usize,
}

/// Offsets in the header of a disk GEOS uses: its border sector, which has the
/// entries of files that aren't in the directory, and what identifies the disk.
const BORDER: usize = 0xAB;
const GEOS_DISK: Range<usize> = 0xAD..0xB1;

/// The sectors `validate` marks used, and the files it deletes.
#[derive(Default)]
struct Survey {
    /// The sectors of every file and directory.
    used: HashSet<Place>,
    /// Each directory's area, with the sectors of the partitions in it. They are
    /// used in this area's map, and can be free in their own.
    areas: Vec<(Area, HashSet<Place>)>,
    unclosed: Vec<Slot>,
}

pub struct Files {
    dev: Device,
    format: &'static Format,
    layout: Layout,
    /// The heads of a hard disk, or 1.
    heads: u16,
    /// Whether a hard disk's next file starts below the directory. DOS 3.0 uses each
    /// side in turn, and starts above it when the drive is switched on.
    below: AtomicBool,
    /// The sectors of the disk's header and of its directory's start. A hard disk's DOS
    /// puts them after any bad blocks.
    header: u16,
    directory: u16,
    /// Set by `end_loops`.
    ending: bool,
}

/// `layout` is the disk's.
pub fn open(dev: Device, format: &'static Format, layout: Layout) -> io::Result<Files> {
    if dev.blocks() != layout.sectors() {
        return Err(err(io::ErrorKind::Unsupported, "the disk's size isn't supported"));
    }
    let heads = format.heads(&layout);
    let (mut header, mut directory) = (format.header as u16, format.directory as u16);
    if format.is_hard_disk() {
        let first = dev.read(0, 1)?;
        (header, directory) = (format.header_in(&first).1, format.directory_in(&first).1);
    }
    Ok(Files { dev, format, layout, heads, below: AtomicBool::new(false), header, directory, ending: false })
}

impl Files {
    fn is_1581(&self) -> bool {
        self.format.has_directories()
    }

    fn sectors(&self, track: u16) -> u16 {
        self.layout.track(track).map_or(0, |t| t.sectors as u16)
    }

    /// The sectors on a track under one head.
    fn head_sectors(&self, track: u16) -> u16 {
        self.sectors(track) / self.heads
    }

    fn is_hard_disk(&self) -> bool {
        self.format.is_hard_disk()
    }

    /// Whether the drive is quicker with a track's sectors in one request. In MAME a 1541, a
    /// 1581 and a 4040 are. An 8250 isn't, and its layout has no steps.
    fn is_quicker_by_track(&self) -> bool {
        self.layout.tracks()[0].steps.is_some()
    }

    fn header(&self, area: Area) -> Place {
        (area.track, self.header)
    }

    /// The files in the directory `dir` that a pattern selects, in the disk's order.
    pub fn select(&self, dir: &[&str], pattern: &str) -> io::Result<Vec<Entry>> {
        let slots = self.used_slots(self.directory(dir)?).map_err(Damaged::in_directory(dir))?;
        Ok(self.selected(&slots, pattern)?.into_iter().map(Slot::to_entry).collect())
    }

    fn selected<'s>(&self, slots: &'s [Slot], pattern: &str) -> io::Result<Vec<&'s Slot>> {
        if pattern.contains([',', '=', ':']) {
            return Err(err(io::ErrorKind::InvalidInput, "names can't contain , = or :"));
        }
        let selects = |name: &[u8]| {
            names::selects(pattern, name.try_into().expect("a name's size"), self.format.after_star)
        };
        let found: Vec<&Slot> = slots.iter().filter(|s| selects(&s.entry[NAME])).collect();
        if !found.is_empty() {
            return Ok(found);
        }
        // As for a name that isn't a pattern, a GEOS file also has the name GEOS
        // displays.
        let geos = slots.iter().filter(|s| s.attributes().geos.is_some());
        Ok(geos.filter(|s| selects(&s.entry[NAME].to_ascii_uppercase())).collect())
    }

    /// The program a drive sends for the directory `dir`, or for only some of its
    /// files.
    pub fn program(&self, dir: &[&str], only: Only) -> io::Result<Vec<u8>> {
        let area = self.directory(dir)?;
        let header = self.read_sector(self.header(area))?;
        let title = header[self.format.name..][..listing::TITLE].try_into().expect("the header has a title");
        let slots = self.used_slots(area).map_err(Damaged::in_directory(dir))?;
        let files = match only {
            Only::All => slots.iter().collect(),
            // A drive stops at the first, if there are two.
            Only::Name(name) => slots.iter().find(|s| s.name() == name).into_iter().collect(),
            Only::Pattern(pattern) => self.selected(&slots, pattern)?,
        };
        let files = files.into_iter().map(|s| Line {
            file_type: s.entry[TYPE],
            name: s.entry[NAME].try_into().expect("a name's size"),
            blocks: le16(&s.entry, BLOCKS),
        });
        let files: Vec<Line> = files.collect();
        Ok(listing::program(title, &files, self.free(area)? as u16, self.format.types))
    }

    /// The free sectors of an area. The directory's track is only for files on a
    /// hard disk.
    fn free(&self, area: Area) -> io::Result<u64> {
        let map = self.map(area)?;
        let for_files = |t: &u16| *t != area.track || self.is_hard_disk();
        Ok((area.first..=area.last).filter(for_files).map(|t| map.count(t) as u64).sum())
    }

    fn block(&self, (track, sector): Place) -> io::Result<u32> {
        match self.layout.track(track) {
            Some(t) if (sector as u32) < t.sectors => Ok(t.first as u32 + sector as u32),
            _ => Err(Damaged::file(Some(format!("track {track} sector {sector}")))),
        }
    }

    fn read_sector(&self, p: Place) -> io::Result<Vec<u8>> {
        self.dev.read(self.block(p)?, 1)
    }

    fn write_sector(&self, p: Place, data: &[u8]) -> io::Result<()> {
        self.dev.write(self.block(p)?, data)
    }

    fn disk(&self) -> Area {
        self.format.whole()
    }

    fn check_writable(&self) -> io::Result<()> {
        let version = self.read_sector(self.header(self.disk()))?[super::VERSION];
        // A drive can read another drive's disk that it doesn't write to.
        let writes = self.dev.disk.layouts();
        let own = writes.iter().all(|l| l.kind != self.layout.kind).then(|| writes.first().and_then(super::for_layout));
        let required = own.flatten().unwrap_or(self.format).version;
        if version == required {
            Ok(())
        } else {
            let fault = Fault::DosVersion { disk: version, required };
            Err(io::Error::new(io::ErrorKind::ReadOnlyFilesystem, fault))
        }
    }

    fn map(&self, area: Area) -> io::Result<Map<'_>> {
        let places = self.map_places(area)?;
        let sectors = places.iter().map(|&p| Ok((p, self.read_sector(p)?))).collect::<io::Result<_>>()?;
        if let Some(&first) = places.first() {
            self.dev.compare(self.block(first)?);
            self.dev.compare(self.block((area.track, self.directory))?);
        }
        Ok(Map { fs: self, area, places, sectors, changed: BTreeSet::new() })
    }

    /// The sectors with the map of an area.
    fn map_places(&self, area: Area) -> io::Result<Vec<Place>> {
        Ok(match self.format.map {
            MapKind::Header if self.format.two_sided => vec![(area.track, 0), (area.track + SIDE, 0)],
            MapKind::Header => vec![(area.track, 0)],
            MapKind::D1581 => vec![(area.track, 1), (area.track, 2)],
            MapKind::D8050(sectors) => sectors.iter().map(|&s| (MAP_8050_TRACK, s as u16)).collect(),
            MapKind::HardDisk => {
                let count = (self.layout.tracks().len() as u16 * self.heads).div_ceil(HEAD_MAPS);
                let mut places = vec![place(&self.read_sector((0, 0))?[MAP_PLACE..])];
                while places.len() < count as usize {
                    let next = place(&self.read_sector(places[places.len() - 1])?);
                    if places.contains(&next) {
                        return Err(in_a_loop(next));
                    }
                    places.push(next);
                }
                places
            }
        })
    }

    /// Calls `each` with the contents of each sector of a chain. Returns the
    /// sectors.
    fn chain(&self, start: Place, each: impl FnMut(&[u8]) -> io::Result<()>) -> io::Result<Vec<Place>> {
        self.chain_with(start, None, each)
    }

    /// The same, for a chain whose track's other used sectors in `map` are read too.
    fn chain_with(&self, start: Place, map: Option<&Map>, each: impl FnMut(&[u8]) -> io::Result<()>) -> io::Result<Vec<Place>> {
        match self.walk(start, map, each)? {
            (places, None) => Ok(places),
            (_, Some(p)) => Err(self.block(p).err().unwrap_or_else(|| in_a_loop(p))),
        }
    }

    /// The same, which stops at a link that can't be followed. Returns the sectors once each, and
    /// where that link goes: to one of them a second time, or off the disk.
    fn walk(&self, start: Place, map: Option<&Map>, mut each: impl FnMut(&[u8]) -> io::Result<()>) -> io::Result<(Vec<Place>, Option<Place>)> {
        let mut places = Vec::new();
        let mut seen = HashSet::new();
        let mut p = start;
        while p.0 != 0 {
            stop::check()?;
            if !seen.insert(p) || self.block(p).is_err() {
                return Ok((places, Some(p)));
            }
            if let Some(map) = map {
                let track = self.block(p)? - p.1 as u32;
                let used = (0..self.sectors(p.0)).filter(|&s| map.is_used((p.0, s)));
                self.dev.read_ahead(track + p.1 as u32, used.map(|s| track + s as u32))?;
            }
            let b = self.read_sector(p)?;
            places.push(p);
            p = place(&b);
            let end = if p.0 != 0 { b.len() } else { (p.1 as usize + 1).max(2) };
            each(&b[2..end])?;
        }
        Ok((places, None))
    }

    /// The entries of a directory, with those that aren't in use.
    fn slots(&self, area: Area) -> io::Result<Vec<Slot>> {
        let mut data = Vec::new();
        let start = (area.track, self.directory);
        // A directory's last sector is used to its end, whatever its link has.
        let (places, stop) = self.walk(start, None, |_| Ok(()))?;
        match stop {
            None => {}
            Some(p) if self.ending && self.block(p).is_ok() && self.check_writable().is_ok() => {
                let last = *places.last().expect("the chain has the sector it comes back to");
                let mut b = self.read_sector(last)?;
                (b[0], b[1]) = (0, 0xFF);
                self.write_sector(last, &b)?;
            }
            Some(p) => return Err(self.block(p).err().unwrap_or_else(|| in_a_loop(p))),
        }
        for sector in places {
            data.extend(self.slots_in(sector)?);
        }
        Ok(data)
    }

    /// The entries in one sector of a directory.
    fn slots_in(&self, sector: Place) -> io::Result<Vec<Slot>> {
        let b = self.read_sector(sector)?;
        Ok(b.as_chunks().0.iter().enumerate().map(|(i, &entry)| Slot { sector, at: i * ENTRY, entry }).collect())
    }

    fn used_slots(&self, area: Area) -> io::Result<Vec<Slot>> {
        let mut slots = self.slots(area)?;
        slots.retain(|s| s.entry[TYPE] != 0);
        Ok(slots)
    }

    fn find(&self, area: Area, name: &str) -> io::Result<Option<Slot>> {
        Ok(self.used_slots(area)?.into_iter().find(|s| s.name() == name))
    }

    fn directory(&self, path: &[&str]) -> io::Result<Area> {
        let mut area = self.disk();
        for (i, name) in path.iter().enumerate() {
            let slot = self.find(area, name).map_err(Damaged::in_directory(&path[..i]))?.ok_or_else(not_found)?;
            area = slot.area().ok_or_else(|| err(io::ErrorKind::NotADirectory, "not a directory"))?;
            if area.last > self.disk().last || !self.format.matches(&self.read_sector(self.header(area)).map_err(Damaged::in_directory(&path[..=i]))?) {
                return Err(err(io::ErrorKind::InvalidData, "the directory hasn't been formatted"));
            }
        }
        Ok(area)
    }

    /// The area of the directory `path` is in, and its last name.
    fn parent<'p>(&self, path: &[&'p str]) -> io::Result<(Area, &'p str)> {
        let (name, dirs) = path.split_last().ok_or_else(is_a_directory)?;
        Ok((self.directory(dirs)?, name))
    }

    fn resolve(&self, path: &[&str]) -> io::Result<(Area, Slot)> {
        let (area, name) = self.parent(path)?;
        let dirs = &path[..path.len() - 1];
        Ok((area, self.find(area, name).map_err(Damaged::in_directory(dirs))?.ok_or_else(not_found)?))
    }

    /// A free entry in the directory. One in a new sector is linked to the
    /// directory by `link`.
    fn free_slot(&self, map: &mut Map) -> io::Result<(Slot, Option<Place>)> {
        let slots = self.slots(map.area)?;
        let last = slots.last().expect("a directory has a sector").sector;
        if let Some(s) = slots.into_iter().find(|s| s.entry[TYPE] == 0) {
            return Ok((s, None));
        }
        let sector = map.next_directory(last)?;
        Ok((Slot { sector, at: 0, entry: [0; ENTRY] }, Some(last)))
    }

    /// Writes an entry in its place. The sector's link isn't part of it.
    fn write_slot(&self, slot: &Slot) -> io::Result<()> {
        let mut b = self.read_sector(slot.sector)?;
        b[slot.at + 2..slot.at + ENTRY].copy_from_slice(&slot.entry[2..]);
        self.write_sector(slot.sector, &b)
    }

    /// Adds an entry whose contents are written, with the map that has them.
    fn commit(&self, map: &mut Map, slot: &Slot, after: Option<Place>) -> io::Result<()> {
        let Some(last) = after else {
            map.flush()?;
            return self.write_slot(slot);
        };
        let mut b = vec![0; self.dev.block_size()];
        b[1] = 0xFF;
        b[2..ENTRY].copy_from_slice(&slot.entry[2..]);
        self.write_sector(slot.sector, &b)?;
        map.flush()?;
        let mut b = self.read_sector(last)?;
        put(&mut b, 0, slot.sector);
        self.write_sector(last, &b)
    }

    /// Deletes files and empty directories, which are all in one directory. Their entries are
    /// written before the map has their sectors free. Nothing is changed if one can't be deleted.
    pub fn delete_all(&mut self, paths: &[Vec<&str>]) -> Result<(), PathError> {
        let about = |path: &[&str], e| (path.iter().map(|n| n.to_string()).collect(), e);
        let first = paths.first().map_or(&[][..], |p| p);
        self.check_writable().map_err(|e| about(first, e))?;
        let (mut area, mut slots) = (self.disk(), Vec::<Slot>::new());
        for path in paths {
            let mut find = || {
                stop::check()?;
                if path.is_empty() {
                    return Err(err(io::ErrorKind::InvalidInput, "cannot delete the root directory"));
                }
                let (own, name) = self.parent(path)?;
                // A path that is there twice is two files with the same name.
                let is_new = |s: &Slot| !slots.iter().any(|t| (t.sector, t.at) == (s.sector, s.at));
                let slot = self.used_slots(own).map_err(Damaged::in_directory(&path[..path.len() - 1]))?.into_iter().find(|s| s.name() == name && is_new(s)).ok_or_else(not_found)?;
                if slot.area().is_some() && !self.used_slots(self.directory(path)?)?.is_empty() {
                    return Err(err(io::ErrorKind::DirectoryNotEmpty, "directory not empty"));
                }
                area = own;
                self.sectors_of(&slot, None)?;
                slots.push(slot);
                Ok(())
            };
            find().map_err(|e| about(path, e))?;
        }
        let delete = || {
            let freed = self.freed_with(area, &slots)?;
            let mut map = self.map(area)?;
            let mut sectors = BTreeMap::new();
            for slot in &slots {
                let sector = match sectors.entry(self.block(slot.sector)?) {
                    btree_map::Entry::Occupied(e) => e.into_mut(),
                    btree_map::Entry::Vacant(e) => e.insert(self.read_sector(slot.sector)?),
                };
                sector[slot.at + TYPE] = 0;
            }
            self.dev.write_blocks(&sectors)?;
            map.release(&freed);
            map.flush()
        };
        delete().map_err(|e| about(first, e))
    }

    /// The sectors a file uses, and where a link of one of its chains that can't be followed goes.
    /// None for a file that wasn't closed, whose last sector doesn't have an end. `map` is as for
    /// `chain_with`.
    fn sectors_of(&self, slot: &Slot, map: Option<&Map>) -> io::Result<(Vec<Place>, Option<Place>)> {
        let a = slot.attributes();
        if !a.closed {
            return Ok((Vec::new(), None));
        }
        if a.file_type == FileType::Partition {
            let (track, sector) = slot.start();
            let first = self.block((track, sector))?;
            let places: io::Result<_> = (first..first + a.blocks as u32).map(|b| self.place_of(b)).collect();
            return Ok((places?, None));
        }
        let mut starts = vec![slot.start()];
        if a.file_type == FileType::Rel || a.geos.is_some() {
            starts.push(place(&slot.entry[SECOND..]));
        }
        if a.geos.is_some() && slot.entry[STRUCTURE] == 1 && self.block(slot.start()).is_ok() {
            starts.extend(self.records(slot)?);
        }
        let (mut places, mut stopped) = (Vec::new(), None);
        for start in starts {
            let (chain, again) = self.walk(start, map, |_| Ok(()))?;
            places.extend(chain);
            // A link off the disk is the one that `validate` reports.
            if again.is_some_and(|p| self.block(p).is_err()) || stopped.is_none() {
                stopped = again;
            }
        }
        Ok((places, stopped))
    }

    /// The sectors that are freed with the files in `slots`, which are in `area`. A file that
    /// loops, or has a link off the disk, is damaged and can run into another file, so none of its
    /// sectors that another file or directory uses is freed. None of them is freed if another one
    /// can't be read.
    fn freed_with(&self, area: Area, slots: &[Slot]) -> io::Result<Vec<Place>> {
        let (mut freed, mut doubtful) = (Vec::new(), Vec::new());
        for slot in slots {
            let (places, stopped) = self.sectors_of(slot, None)?;
            if stopped.is_some() { &mut doubtful } else { &mut freed }.extend(places);
        }
        if doubtful.is_empty() {
            return Ok(freed);
        }
        let mut others = Survey::default();
        if self.survey(self.disk(), &[], slots, &mut others).is_ok() {
            let partitions = others.areas.iter().find(|a| a.0 == area).map(|a| &a.1);
            doubtful.retain(|p| !others.used.contains(p) && !partitions.is_some_and(|x| x.contains(p)));
            freed.extend(doubtful);
        }
        Ok(freed)
    }

    /// Deletes every file that wasn't closed, and marks free each sector that no
    /// other file or directory has. Changes nothing if a file is damaged.
    pub fn validate(&mut self) -> Result<(), PathError> {
        let about_disk = |e| (Vec::new(), e);
        self.check_writable().map_err(about_disk)?;
        let mut survey = Survey::default();
        self.survey(self.disk(), &[], &[], &mut survey)?;
        self.apply(&survey).map_err(about_disk)
    }

    /// Adds the files and directories of an area, whose directory is `path`, but for the files in
    /// `without`.
    fn survey(&self, area: Area, path: &[String], without: &[Slot], survey: &mut Survey) -> Result<(), PathError> {
        let about_dir = |e| {
            let names: Vec<&str> = path.iter().map(String::as_str).collect();
            (path.to_vec(), Damaged::in_directory(&names)(e))
        };
        let header = self.read_sector(self.header(area)).map_err(about_dir)?;
        survey.used.insert(self.header(area));
        survey.used.extend(self.map_places(area).map_err(about_dir)?);
        survey.used.extend(self.bad_blocks().map_err(about_dir)?);
        if self.format.two_sided {
            // DOS doesn't use the rest of the track with the second side's map.
            let track = area.track + SIDE;
            survey.used.extend((0..self.sectors(track)).map(|s| (track, s)));
        }
        let map = self.map(area).map_err(|e| (Vec::new(), e))?;
        let mut slots = self.slots(area).map_err(about_dir)?;
        if path.is_empty() && header[GEOS_DISK] == *b"GEOS" && header[BORDER] != 0 {
            let sector = place(&header[BORDER..]);
            slots.extend(self.slots_in(sector).map_err(about_dir)?);
        }
        survey.used.extend(slots.iter().map(|s| s.sector));
        slots.retain(|s| s.entry[TYPE] != 0 && !without.iter().any(|w| (w.sector, w.at) == (s.sector, s.at)));
        // The map shows where the files are if it has few more sectors used than they have.
        let blocks: usize = slots.iter().map(|s| s.attributes().blocks as usize).sum();
        let sectors = (area.first..=area.last).flat_map(|t| (0..self.sectors(t)).map(move |s| (t, s)));
        let used = sectors.filter(|&p| map.is_used(p) && !survey.used.contains(&p)).count();
        let map = (self.is_quicker_by_track() && used <= blocks + blocks / 16).then_some(&map);
        let mut partitions = HashSet::new();
        for slot in slots {
            let a = slot.attributes();
            if !a.closed {
                survey.unclosed.push(slot);
                continue;
            }
            let path = [path, &[slot.name()]].concat();
            let (sectors, stopped) = self.sectors_of(&slot, map).map_err(|e| (path.clone(), e))?;
            if let Some(e) = stopped.and_then(|p| self.block(p).err()) {
                return Err((path.clone(), e));
            }
            if a.file_type != FileType::Partition {
                survey.used.extend(sectors);
                continue;
            }
            partitions.extend(sectors);
            let inside = |d: &Area| d.first >= area.first && d.last <= area.last && *d != area;
            if let Some(dir) = slot.area().filter(inside)
                && self.format.matches(&self.read_sector(self.header(dir)).map_err(|e| (path.clone(), e))?)
            {
                self.survey(dir, &path, without, survey)?;
            }
        }
        survey.areas.push((area, partitions));
        Ok(())
    }

    fn apply(&self, survey: &Survey) -> io::Result<()> {
        let mut maps = Vec::new();
        for (area, partitions) in &survey.areas {
            let mut map = self.map(*area)?;
            for (track, head) in (area.first..=area.last).flat_map(|t| (0..self.heads).map(move |h| (t, h))) {
                let sectors = self.head_sectors(track);
                let used = |s: &u16| {
                    let p = (track, head * sectors + s);
                    survey.used.contains(&p) || partitions.contains(&p)
                };
                let bits = (0..sectors).filter(|s| !used(s)).fold(0, |bits, s| bits | 1 << s);
                if map.bits(track, head) != bits || map.head_count(track, head) as u32 != bits.count_ones() {
                    map.set(track, head, bits);
                }
            }
            maps.push(map);
        }
        for slot in &survey.unclosed {
            let mut slot = Slot { entry: slot.entry, ..*slot };
            slot.entry[TYPE] = 0;
            self.write_slot(&slot)?;
        }
        maps.iter_mut().try_for_each(Map::flush)
    }

    /// The bad blocks of a hard disk, with those that have the list of them. None for any
    /// other disk.
    pub fn bad_blocks(&self) -> io::Result<Vec<Place>> {
        let (mut bad, lists) = self.bad_block_list()?;
        bad.extend(lists);
        bad.sort();
        bad.dedup();
        Ok(bad)
    }

    /// The bad blocks of a hard disk, and the blocks that have the list of them.
    ///
    /// After its link, each block of the list has a $FF, a track and the bad sectors on
    /// the track, and the same for each other track. A second $FF ends it.
    pub fn bad_block_list(&self) -> io::Result<(Vec<Place>, HashSet<Place>)> {
        const END: u8 = 0xFF;
        let (mut bad, mut lists) = (Vec::new(), HashSet::new());
        if !self.is_hard_disk() {
            return Ok((bad, lists));
        }
        let mut at = place(&self.first_sector()?);
        if at == (0, 0) {
            // The disk hasn't been formatted.
            return Ok((bad, lists));
        }
        let (mut track, mut after_end) = (at.0, false);
        'list: loop {
            if !lists.insert(at) {
                return Err(err(io::ErrorKind::InvalidData, "the list of bad sectors is damaged"));
            }
            let list = self.read_sector(at)?;
            for &b in &list[2..] {
                match (after_end, b) {
                    (true, END) => break 'list,
                    (false, END) => after_end = true,
                    (true, _) => (track, after_end) = (b as u16, false),
                    (false, _) => bad.push((track, b as u16)),
                }
            }
            if list[0] == END {
                break;
            }
            at = place(&list);
        }
        bad.retain(|&p| self.block(p).is_ok() && !lists.contains(&p));
        bad.sort();
        bad.dedup();
        Ok((bad, lists))
    }

    /// Whether `blocks` are used by nothing. The map then has them used, the blocks that
    /// DOS uses itself, and as many as the files' counts in the directory.
    pub fn are_unused(&self, blocks: &[Place]) -> io::Result<bool> {
        if !self.has_map()? {
            return Ok(false);
        }
        let disk = self.disk();
        let mut own: HashSet<Place> = HashSet::from([self.header(disk)]);
        own.extend(self.map_places(disk)?);
        own.extend(self.chain((disk.track, self.directory), |_| Ok(()))?);
        own.extend(self.bad_block_list()?.1);
        if blocks.iter().any(|p| own.contains(p)) {
            return Ok(false);
        }
        let map = self.map(disk)?;
        let is_used = |p: &Place| {
            let sectors = self.head_sectors(p.0);
            map.bits(p.0, p.1 / sectors) & 1 << (p.1 % sectors) == 0
        };
        let first = self.format.first;
        let ours = own.iter().chain(blocks).filter(|p| p.0 >= first && is_used(p)).count();
        let used: usize = self
            .layout
            .tracks()
            .iter()
            .filter(|t| t.number >= first)
            .map(|t| (t.sectors as u16 - map.count(t.number)) as usize)
            .sum();
        let slots = self.used_slots(disk)?;
        let files: usize = slots.iter().map(|s| s.attributes().blocks as usize).sum();
        Ok(slots.iter().all(|s| s.attributes().closed) && used == ours + files)
    }

    /// Which of `blocks`, whose data are zeros if they haven't been read, are used: those
    /// that the directory, or a block that isn't free, has the place of. All of them on a
    /// disk without a map.
    pub fn used(&self, blocks: &[Place]) -> io::Result<Vec<Place>> {
        if !self.has_map()? {
            return Ok(blocks.to_vec());
        }
        let map = self.map(self.disk())?;
        let mut found: HashSet<Place> = self.first_sector()?[super::PLACES].chunks(2).map(place).collect();
        for track in self.layout.tracks().iter().filter(|t| t.number >= self.format.first) {
            let sectors = self.head_sectors(track.number);
            for sector in 0..track.sectors as u16 {
                let p = (track.number, sector);
                if map.bits(p.0, sector / sectors) & 1 << (sector % sectors) == 0 || blocks.contains(&p) {
                    found.insert(place(&self.read_sector(p)?));
                }
            }
        }
        for slot in self.used_slots(self.disk())? {
            found.insert(slot.start());
            if slot.attributes().file_type == FileType::Rel {
                found.insert(place(&slot.entry[SECOND..]));
            }
        }
        Ok(blocks.iter().copied().filter(|p| found.contains(p)).collect())
    }

    /// The free sectors of the disk. None when the map is damaged: a count isn't that of
    /// its bits, or files have sectors that the map has free.
    pub fn free_sectors(&self) -> io::Result<Option<HashSet<Place>>> {
        let disk = self.disk();
        let map = self.map(disk)?;
        let mut sectors = HashSet::new();
        for track in self.layout.tracks().iter().filter(|t| t.number >= self.format.first) {
            for head in 0..self.heads {
                let bits = map.bits(track.number, head);
                if bits.count_ones() != map.head_count(track.number, head) as u32 {
                    return Ok(None);
                }
                let first = head * self.head_sectors(track.number);
                sectors.extend((0..self.head_sectors(track.number)).filter(|s| bits >> s & 1 != 0).map(|s| (track.number, first + s)));
            }
        }
        let mut own = self.map_places(disk)?;
        own.push(self.header(disk));
        own.extend(self.chain((disk.track, self.directory), |_| Ok(()))?);
        let slots = self.used_slots(disk)?;
        let closed = || slots.iter().filter(|s| s.attributes().closed);
        own.extend(closed().map(|s| s.start()));
        let used = self.layout.sectors() as usize - sectors.len();
        let files: usize = closed().map(|s| s.attributes().blocks as usize).sum();
        Ok((!own.iter().any(|p| sectors.contains(p)) && files <= used).then_some(sectors))
    }

    /// Whether a hard disk has a map, which a disk that hasn't been formatted doesn't.
    fn has_map(&self) -> io::Result<bool> {
        Ok(place(&self.first_sector()?[MAP_PLACE..]) != (0, 0))
    }

    /// Which of `blocks` have data: those that aren't free, and aren't this disk's own bad
    /// blocks. On a disk without a map, those that aren't all zeros.
    pub fn with_data(&self, blocks: &[Place]) -> io::Result<Vec<Place>> {
        // The first track isn't copied.
        let mut blocks = blocks.to_vec();
        blocks.retain(|p| p.0 >= self.format.first);
        if !self.has_map()? {
            let mut used = Vec::new();
            for p in blocks {
                if self.read_sector(p)?.iter().any(|&b| b != 0) {
                    used.push(p);
                }
            }
            return Ok(used);
        }
        let own = self.bad_blocks()?;
        let map = self.map(self.disk())?;
        blocks.retain(|p| {
            let sectors = self.head_sectors(p.0);
            !own.contains(p) && map.bits(p.0, p.1 / sectors) & 1 << (p.1 % sectors) == 0
        });
        Ok(blocks)
    }

    /// Marks `blocks` used in the map.
    pub fn mark_used(&mut self, blocks: &[Place]) -> io::Result<()> {
        if !self.has_map()? {
            return Ok(());
        }
        let mut map = self.map(self.disk())?;
        for &(track, sector) in blocks {
            let sectors = self.head_sectors(track);
            let (head, bit) = (sector / sectors, 1 << (sector % sectors));
            if map.bits(track, head) & bit != 0 {
                map.set(track, head, map.bits(track, head) & !bit);
            }
        }
        map.flush()
    }

    /// A hard disk's first sector, which has the places of the others.
    pub fn first_sector(&self) -> io::Result<Vec<u8>> {
        self.read_sector((0, 0))
    }

    /// Changes the first sector to have the places of the header, directory and map in
    /// `new`, another disk's, if this one has others.
    pub fn set_places(&mut self, new: &[u8]) -> io::Result<()> {
        let own = self.first_sector()?;
        if own[super::PLACES] == new[super::PLACES] {
            return Ok(());
        }
        self.replace_places(own, new)
    }

    /// Changes the first sector to be `own`, with the places that this disk has.
    pub fn keep_first_sector(&mut self, own: Vec<u8>) -> io::Result<()> {
        let new = self.first_sector()?;
        self.replace_places(own, &new)
    }

    fn replace_places(&mut self, mut own: Vec<u8>, new: &[u8]) -> io::Result<()> {
        own[super::PLACES].copy_from_slice(&new[super::PLACES]);
        (self.header, self.directory) = (self.format.header_in(&own).1, self.format.directory_in(&own).1);
        self.write_sector((0, 0), &own)
    }

    fn place_of(&self, block: u32) -> io::Result<Place> {
        let t = self.layout.tracks().iter().find(|t| (t.first..t.first + t.sectors as u64).contains(&(block as u64)));
        t.map(|t| (t.number, (block as u64 - t.first) as u16))
            .ok_or_else(|| err(io::ErrorKind::InvalidData, "the partition extends beyond the end of the disk"))
    }

    /// The starts of a GEOS file's records. One with track 0 is missing.
    fn records(&self, slot: &Slot) -> io::Result<Vec<Place>> {
        Ok(self.read_sector(slot.start())?[2..].as_chunks::<2>().0.iter().map(|r| place(r)).collect())
    }

    /// Writes a GEOS file as a Convert file.
    fn read_geos(&self, slot: &Slot, to: &mut dyn Write) -> io::Result<()> {
        to.write_all(&convert::first_block(&slot.entry))?;
        let mut icon = self.read_sector(place(&slot.entry[SECOND..]))?;
        to.write_all(&icon.split_off(2))?;
        if slot.entry[STRUCTURE] == 0 {
            return self.chain(slot.start(), |b| to.write_all(b)).map(|_| ());
        }
        let mut sizes = Vec::with_capacity(DATA);
        let mut contents = Vec::new();
        // The end of the contents, without what fills the last block.
        let mut end = 0;
        for record in self.records(slot)? {
            if record.0 == 0 {
                sizes.extend([0, record.1 as u8]);
                continue;
            }
            let mut last = 0;
            let sectors = self.chain(record, |b| {
                last = b.len();
                contents.extend_from_slice(b);
                Ok(())
            })?;
            let count = u8::try_from(sectors.len())
                .map_err(|_| Damaged::file(None))?;
            sizes.extend([count, last as u8 + 1]);
            end = contents.len();
            contents.resize(end + DATA - last, 0);
        }
        contents.truncate(end);
        to.write_all(&sizes)?;
        to.write_all(&contents)
    }

    /// Writes a chain of sectors from `from`.
    fn write_part(&self, new: &mut NewBlocks, part: &Part, from: &mut dyn Read) -> io::Result<()> {
        for (i, &p) in part.places.iter().enumerate() {
            stop::check()?;
            let mut b = vec![0; self.dev.block_size()];
            let next = part.places.get(i + 1);
            let size = if next.is_some() { DATA } else { part.last };
            put(&mut b, 0, next.copied().unwrap_or((0, size as u16 + 1)));
            from.read_exact(&mut b[2..2 + size])?;
            new.add(self.block(p)?, b)?;
        }
        Ok(())
    }

    /// Writes a new PRG, SEQ or USR file and sets its place in `entry`.
    fn write_plain(
        &self,
        new: &mut NewBlocks,
        map: &mut Map,
        entry: &mut [u8; ENTRY],
        size: u64,
        from: &mut dyn Read,
    ) -> io::Result<usize> {
        let places = map.file(self.blocks(size)?)?;
        put(entry, START, places[0]);
        let part = Part { last: last_bytes(size), places };
        self.write_part(new, &part, from)?;
        Ok(part.places.len())
    }

    /// The sectors for `size` bytes. An empty file has one.
    fn blocks(&self, size: u64) -> io::Result<usize> {
        let blocks = size.div_ceil(DATA as u64).max(1);
        if blocks > self.layout.sectors() { Err(full()) } else { Ok(blocks as usize) }
    }

    /// Writes a new REL file. Its last record is filled to its length.
    fn write_rel(
        &self,
        new: &mut NewBlocks,
        map: &mut Map,
        entry: &mut [u8; ENTRY],
        record_length: u8,
        size: u64,
        from: &mut dyn Read,
    ) -> io::Result<usize> {
        if record_length == 0 || record_length as usize > DATA {
            return Err(err(io::ErrorKind::InvalidInput, "a REL file's records are 1 to 254 bytes"));
        }
        // DOS makes a REL file with an empty record in it.
        let full_size = size.next_multiple_of(record_length as u64).max(record_length as u64);
        let mut blank = vec![0; record_length as usize];
        if size == 0 {
            blank[0] = 0xFF;
        }
        let mut from = from.chain(blank.as_slice());

        let count = self.blocks(full_size)?;
        let most = self.format.groups * GROUP * PLACES;
        let has_super = self.format.groups > 1;
        if count > most {
            return Err(err(
                io::ErrorKind::FileTooLarge,
                match most {
                    0 => "REL files require CBM DOS V2 or later".to_string(),
                    _ => format!("REL files can be a maximum of {} bytes on this disk", most * DATA),
                },
            ));
        }
        let (mut data, mut sides, mut top) = (Vec::new(), Vec::new(), None);
        for i in 0..count {
            data.push(match data.last() {
                Some(&last) => map.next(last)?,
                None => map.first()?,
            });
            if i % PLACES == 0 {
                sides.push(map.next(data[i])?);
                if i == 0 && has_super {
                    top = Some(map.next(data[i])?);
                }
            }
        }
        put(entry, START, data[0]);
        put(entry, SECOND, top.unwrap_or(sides[0]));
        entry[RECORD_LENGTH] = record_length;
        let part = Part { last: last_bytes(full_size), places: data };
        for (i, (&side, data)) in sides.iter().zip(part.places.chunks(PLACES)).enumerate() {
            let mut b = vec![0; self.dev.block_size()];
            put(&mut b, 0, sides.get(i + 1).copied().unwrap_or((0, 15 + data.len() as u16 * 2)));
            b[2] = (i % GROUP) as u8;
            b[3] = record_length;
            let group = &sides[i / GROUP * GROUP..];
            group.iter().take(GROUP).enumerate().for_each(|(k, &p)| put(&mut b, 4 + k * 2, p));
            data.iter().enumerate().for_each(|(k, &p)| put(&mut b, 16 + k * 2, p));
            new.hold(self.block(side)?, b);
        }
        if let Some(top) = top {
            let mut b = vec![0; self.dev.block_size()];
            put(&mut b, 0, sides[0]);
            b[2] = SUPER;
            sides.iter().step_by(GROUP).enumerate().for_each(|(k, &p)| put(&mut b, 3 + k * 2, p));
            new.hold(self.block(top)?, b);
        }
        self.write_part(new, &part, &mut from)?;
        Ok(count + sides.len() + top.is_some() as usize)
    }

    /// Writes a new GEOS file from a Convert file.
    fn write_geos(
        &self,
        new: &mut NewBlocks,
        map: &mut Map,
        entry: &mut [u8; ENTRY],
        size: u64,
        from: &mut dyn Read,
    ) -> io::Result<usize> {
        let invalid = || io::Error::new(io::ErrorKind::InvalidData, SourceError("not a Convert file"));
        let mut left = size;
        let mut block = |from: &mut dyn Read| {
            left = left.checked_sub(DATA as u64).ok_or_else(invalid)?;
            let mut b = [0; DATA];
            from.read_exact(&mut b).map(|_| b)
        };
        let own = convert::entry(&block(from)?).ok_or_else(invalid)?;
        entry[TYPE] = own[TYPE] | CLOSED;
        entry[STRUCTURE..BLOCKS].copy_from_slice(&own[STRUCTURE..BLOCKS]);
        let icon = block(from)?;
        let sizes = if own[STRUCTURE] == 1 { Some(block(from)?) } else { None };

        // Each part's sectors and the bytes in its last.
        let parts: Vec<(usize, usize)> = match &sizes {
            None => vec![(self.blocks(left)?, last_bytes(left))],
            Some(s) => {
                let records = s.as_chunks::<2>().0.iter().filter(|r| r[0] != 0);
                records.map(|r| (r[0] as usize, (r[1] as usize).max(1) - 1)).collect()
            }
        };
        // Every part but the last fills its last block.
        let last = parts.last().map_or(0, |p| p.1);
        let blocks: usize = parts.iter().map(|p| p.0).sum();
        if left < (blocks * DATA) as u64 - if blocks > 0 { (DATA - last) as u64 } else { 0 } {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, SourceError("the file is damaged")));
        }

        let own_sectors = 1 + sizes.is_some() as usize;
        let places = map.file(own_sectors + blocks)?;
        let (own, mut rest) = places.split_at(own_sectors);
        let parts: Vec<Part> = parts
            .into_iter()
            .map(|(count, last)| {
                let (part, after) = rest.split_at(count);
                rest = after;
                Part { places: part.to_vec(), last }
            })
            .collect();
        let mut one = |p: Place, b: &[u8; DATA]| {
            let part = Part { places: vec![p], last: DATA };
            self.write_part(new, &part, &mut b.as_slice())
        };
        put(entry, SECOND, own[0]);
        one(own[0], &icon)?;
        match sizes {
            None => put(entry, START, parts[0].places[0]),
            Some(mut records) => {
                let used = records.as_chunks_mut::<2>().0.iter_mut().filter(|r| r[0] != 0);
                used.zip(&parts).for_each(|(r, part)| put(r, 0, part.places[0]));
                put(entry, START, own[1]);
                one(own[1], &records)?;
            }
        }
        for (i, part) in parts.iter().enumerate() {
            self.write_part(new, part, from)?;
            if i + 1 < parts.len() {
                io::copy(&mut from.take((DATA - part.last) as u64), &mut io::sink())?;
            }
        }
        Ok(own_sectors + blocks)
    }
}

/// Bytes in the last sector of a file of `size` bytes.
fn last_bytes(size: u64) -> usize {
    match (size % DATA as u64) as usize {
        0 if size > 0 => DATA,
        n => n,
    }
}

fn not_found() -> io::Error {
    err(io::ErrorKind::NotFound, "not found")
}

fn names_of(path: &[String]) -> Vec<&str> {
    path.iter().map(String::as_str).collect()
}

impl Files {
    fn no_directories(&self) -> String {
        let kind = super::with_directories();
        let required = match self.dev.is_image() {
            true => format!("a .{} file", image::extension_of(kind)),
            false => format!("a {kind} drive"),
        };
        format!("directories require {required}")
    }

    /// The directory of the path `typed` from the directory `from`, and the start in `typed`
    /// of what follows it. A `/` is part of a file's name, but after the name of a 1581
    /// disk's directory it separates the two, and at the start of a path in one it
    /// goes up a level.
    fn enter_directories(&mut self, from: &[&str], typed: &str) -> Result<(Vec<String>, usize), WrongPath> {
        let mut dir: Vec<String> = from.iter().map(|n| n.to_string()).collect();
        let mut start = 0;
        if self.is_1581() {
            while typed[start..].starts_with('/') && dir.pop().is_some() {
                start += 1;
            }
            if &typed[start..] == "/" {
                return Err(WrongPath::AboveRoot);
            }
            let mut from = start;
            while let Some(at) = typed[from..].find('/').map(|n| from + n) {
                from = at + 1;
                let Ok(name) = self.on_disk(&names_of(&dir), &typed[start..at]) else { continue };
                dir.push(name);
                match self.stat(&names_of(&dir)) {
                    Ok(e) if e.kind == Kind::Dir => start = from,
                    Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(WrongPath::At { path: dir, error: e }),
                    _ => {
                        dir.pop();
                    }
                }
            }
        }
        Ok((dir, start))
    }
}

impl Patterns for Files {
    fn pattern(&mut self, from: &[&str], typed: &str) -> Result<Option<(Vec<String>, usize)>, WrongPath> {
        if !names::is_pattern(typed) {
            return Ok(None);
        }
        let (dir, start) = self.enter_directories(from, typed)?;
        Ok(names::is_pattern(&typed[start..]).then_some((dir, start)))
    }

    fn select(&mut self, dir: &[&str], pattern: &str) -> io::Result<Vec<Entry>> {
        Files::select(self, dir, pattern)
    }

    fn delete_all(&mut self, paths: &[Vec<&str>]) -> Result<(), PathError> {
        Files::delete_all(self, paths)
    }
}

impl BadBlocks for Files {
    fn bad_blocks(&self) -> io::Result<Vec<Place>> {
        Files::bad_blocks(self)
    }

    fn bad_block_list(&self) -> io::Result<(Vec<Place>, HashSet<Place>)> {
        Files::bad_block_list(self)
    }

    fn are_unused(&self, blocks: &[Place]) -> io::Result<bool> {
        Files::are_unused(self, blocks)
    }

    fn used(&self, blocks: &[Place]) -> io::Result<Vec<Place>> {
        Files::used(self, blocks)
    }

    fn with_data(&self, blocks: &[Place]) -> io::Result<Vec<Place>> {
        Files::with_data(self, blocks)
    }

    fn mark_used(&mut self, blocks: &[Place]) -> io::Result<()> {
        Files::mark_used(self, blocks)
    }

    fn first_sector(&self) -> io::Result<Vec<u8>> {
        Files::first_sector(self)
    }

    fn set_places(&mut self, new: &[u8]) -> io::Result<()> {
        Files::set_places(self, new)
    }

    fn keep_first_sector(&mut self, own: Vec<u8>) -> io::Result<()> {
        Files::keep_first_sector(self, own)
    }
}

impl Filesystem for Files {
    fn volume(&mut self) -> io::Result<Volume> {
        let h = self.read_sector(self.header(self.disk()))?;
        Ok(Volume {
            name: self.format.name(&h).unwrap_or_default(),
            starts_path: true,
            filesystem: Some(super::describe(&super::text(&h[self.format.id + 3..][..2]))),
            id: Some(super::text(&h[self.format.id..][..2])),
            block_size: self.dev.block_size() as u32,
            unit: Unit::Blocks,
        })
    }

    fn rules(&self) -> Rules {
        let directories = match self.is_1581() {
            true => Directories::Sized {
                create: "Use mkdir --blocks to create it",
                mv: "mv moves within a single directory on a CBM DOS disk",
            },
            false => Directories::None { error: self.no_directories(), on_pc: false },
        };
        Rules { form: "CBM DOS", keeps_order: true, directories }
    }

    fn free_blocks(&mut self) -> io::Result<u64> {
        self.free(self.disk())
    }

    fn stat(&mut self, path: &[&str]) -> io::Result<Entry> {
        if path.is_empty() {
            let blocks = self.layout.sectors() as u16;
            return Ok(Entry {
                name: self.volume()?.name,
                kind: Kind::Dir,
                size: 0,
                attributes: fs::Attributes::Cbm(Attributes::directory(blocks)),
            });
        }
        Ok(self.resolve(path)?.1.to_entry())
    }

    fn end_loops(&mut self, on: bool) {
        self.ending = on;
    }

    fn directory_id(&mut self, dir: &[&str]) -> io::Result<u32> {
        Ok(self.directory(dir)?.track.into())
    }

    fn list(&mut self, dir: &[&str]) -> io::Result<Vec<Entry>> {
        let area = self.directory(dir)?;
        Ok(self.used_slots(area).map_err(Damaged::in_directory(dir))?.iter().map(Slot::to_entry).collect())
    }

    fn on_disk(&mut self, dir: &[&str], typed: &str) -> io::Result<String> {
        let slots = self.used_slots(self.directory(dir)?).map_err(Damaged::in_directory(dir))?;
        let names: Vec<String> = slots.iter().map(Slot::name).collect();
        if let Some(name) = names::find(names.iter(), typed) {
            return Ok(name.clone());
        }
        // A GEOS file's name on the PC is the one GEOS displays.
        let geos = slots.iter().filter(|s| s.attributes().geos.is_some()).map(Slot::name);
        match geos.into_iter().find(|n| names::geos(n).eq_ignore_ascii_case(typed)) {
            Some(name) => Ok(name),
            None => names::new(typed),
        }
    }

    /// The lines a C64 displays for a directory, or some of its files.
    fn listing(&mut self, dir: &[&str], only: Only, _: &str, _: NaiveDate) -> io::Result<Vec<String>> {
        let program = self.program(dir, only)?;
        Ok(listing::list(&program).iter().map(|line| listing::styled(line)).collect())
    }

    fn shown(&self, name: &str) -> String {
        names::display(name)
    }

    fn is_same(&self, a: &str, b: &str) -> bool {
        a == b
    }

    fn is_volume(&self, name: &str, typed: &str) -> bool {
        names::is_typed(name, typed)
    }

    fn path(&mut self, from: &[&str], typed: &str) -> Result<Vec<String>, WrongPath> {
        let (mut dir, at) = self.enter_directories(from, typed)?;
        let rest = &typed[at..];
        if !rest.is_empty() {
            let name = self.on_disk(&names_of(&dir), rest).map_err(|e| WrongPath::new(&dir, rest, e))?;
            dir.push(name);
        }
        Ok(dir)
    }

    fn patterns(&mut self) -> Option<&mut dyn Patterns> {
        Some(self)
    }

    fn validate(&mut self) -> Result<(), PathError> {
        Files::validate(self)
    }

    /// One on a 1581 disk has a fixed size.
    fn new_directory(&self, options: &Typed) -> io::Result<fs::Attributes> {
        if !self.is_1581() {
            return Err(err(io::ErrorKind::Unsupported, self.no_directories()));
        }
        let invalid = |why| err(io::ErrorKind::InvalidInput, why);
        let blocks = *options.value::<u16>("blocks").ok_or_else(|| invalid("mkdir requires --blocks on a CBM DOS disk"))?;
        if !is_directory_size(blocks) {
            return Err(invalid("--blocks: must be a multiple of 40, minimum 120"));
        }
        Ok(fs::Attributes::Cbm(Attributes::directory(blocks)))
    }

    fn adopt(&self, contents: Vec<u8>, attributes: &fs::Attributes) -> (Vec<u8>, fs::Attributes) {
        (contents, fs::Attributes::Cbm(Attributes::of(attributes)))
    }

    fn pc_directory(&self, name: &str) -> String {
        names::pc(name, false)
    }

    fn to_pc(&self, e: &Entry, to: To, options: &Typed, taken: &mut HashSet<PathBuf>) -> Result<Option<PcFile>, String> {
        let a = pc::attributes(e);
        let o = pc::GetOptions { pc64: options.has("pc64"), text: options.has("to_ascii") };
        let pc::Outgoing { path, header, text } = match to {
            To::Directory(dir) => pc::pc_file(dir, e, a, o, taken)?,
            To::Chosen(path) => pc::chosen_file(path, e, a, o)?,
        };
        let is_new = taken.insert(lower(&path));
        Ok(is_new.then(|| PcFile { path, form: Form::After(header, text.then_some(pc::to_pc)) }))
    }

    fn text(&self, e: &Entry, options: &Typed) -> Result<Option<ToPc>, String> {
        if !options.has("to_ascii") {
            return Ok(None);
        }
        if e.kind == Kind::File {
            pc::check_text(pc::attributes(e))?;
        }
        Ok(Some(pc::to_pc))
    }

    fn incoming(&self, path: &Path, name: &str, _: DateStamp, options: &Typed) -> Result<Incoming, String> {
        let text = options.has("to_petscii");
        let new = pc::incoming(path, name, options.value("file_type").copied(), text)?;
        Ok(Incoming {
            name: new.name,
            attributes: fs::Attributes::Cbm(new.attributes),
            contents: Contents::File { skip: new.header, convert: text.then_some(pc::from_pc) },
        })
    }

    fn follow(&mut self, _: &[&str]) -> io::Result<Option<Vec<String>>> {
        Ok(None)
    }

    fn read(&mut self, file: &[&str], to: &mut dyn Write) -> io::Result<()> {
        let (_, slot) = self.resolve(file)?;
        let a = slot.attributes();
        if a.file_type == FileType::Partition {
            return Err(partition(&slot));
        }
        if !a.closed {
            return Err(err(io::ErrorKind::InvalidData, "is an unclosed file. Use validate to delete it"));
        }
        if a.geos.is_some() {
            return self.read_geos(&slot, to);
        }
        self.chain(slot.start(), |b| to.write_all(b)).map(|_| ())
    }

    fn create(&mut self, file: &[&str], size: u64, from: &mut dyn Read, attributes: &fs::Attributes) -> io::Result<()> {
        self.check_writable()?;
        let (area, name) = self.parent(file)?;
        let a = Attributes::of(attributes);
        let bytes = names::bytes(name)?;
        let in_it = Damaged::in_directory(&file[..file.len() - 1]);
        let old = self.find(area, name).map_err(&in_it)?;
        if let Some(old) = old.as_ref().filter(|s| s.attributes().file_type == FileType::Partition) {
            return Err(partition(old));
        }
        let freed = self.freed_with(area, old.as_slice())?;
        let mut map = self.map(area)?;
        let (mut slot, after) = match old {
            Some(s) => (Slot { entry: [0; ENTRY], ..s }, None),
            None => self.free_slot(&mut map).map_err(&in_it)?,
        };
        let e = &mut slot.entry;
        e.fill(0);
        e[NAME].copy_from_slice(&names::padded(&bytes));
        e[TYPE] = a.file_type as u8 | CLOSED;
        let mut new = if self.is_quicker_by_track() { NewBlocks::new(&self.dev) } else { NewBlocks::one_by_one(&self.dev) };
        let blocks = if a.geos.is_some() {
            self.write_geos(&mut new, &mut map, e, size, from)?
        } else if a.file_type == FileType::Rel {
            self.write_rel(&mut new, &mut map, e, a.record_length, size, from)?
        } else {
            self.write_plain(&mut new, &mut map, e, size, from)?
        };
        new.finish()?;
        if a.locked {
            e[TYPE] |= LOCKED;
        }
        e[BLOCKS..].copy_from_slice(&(blocks as u16).to_le_bytes());
        self.commit(&mut map, &slot, after)?;
        map.release(&freed);
        map.flush()
    }

    fn mkdir(&mut self, dir: &[&str], attributes: &fs::Attributes) -> io::Result<()> {
        self.check_writable()?;
        if !self.is_1581() {
            return Err(err(io::ErrorKind::Unsupported, format!("directories require a {} drive", super::with_directories())));
        }
        let (area, name) = self.parent(dir)?;
        let a = Attributes::of(attributes);
        let bytes = names::bytes(name)?;
        if self.find(area, name).map_err(Damaged::in_directory(&dir[..dir.len() - 1]))?.is_some() {
            return Err(err(io::ErrorKind::AlreadyExists, "already exists"));
        }
        if !is_directory_size(a.blocks) {
            return Err(err(
                io::ErrorKind::InvalidInput,
                format!("a directory's size is a multiple of {DIRECTORY_STEP} blocks, minimum {SMALLEST_DIRECTORY}"),
            ));
        }
        // The highest tracks, as files use those nearest the directory first.
        let tracks = a.blocks / DIRECTORY_STEP;
        let mut map = self.map(area)?;
        let empty = |t: u16| map.bits(t, 0).count_ones() as u16 == self.sectors(t);
        let first = (area.first..=(area.last + 1).saturating_sub(tracks))
            .rev()
            .find(|&f| (f..f + tracks).all(empty))
            .ok_or_else(|| {
                let why = format!("not enough contiguous free space for {} blocks", a.blocks);
                io::Error::new(io::ErrorKind::StorageFull, WithAdvice(why, "Delete files or use a smaller --blocks"))
            })?;
        let new = Area { track: first, first, last: first + tracks - 1 };

        let (mut slot, after) = self.free_slot(&mut map).map_err(Damaged::in_directory(&dir[..dir.len() - 1]))?;
        let header = self.read_sector(self.header(self.disk()))?;
        let id = [header[self.format.id], header[self.format.id + 1]];
        let empty = self.format.empty_area(&self.layout, &new, &bytes, id);
        self.dev.write_blocks(&empty.into_iter().map(|(block, data)| (block as u32, data)).collect())?;
        for t in first..=new.last {
            map.set(t, 0, 0);
        }
        let e = &mut slot.entry;
        e.fill(0);
        e[NAME].copy_from_slice(&names::padded(&bytes));
        e[TYPE] = FileType::Partition as u8 | CLOSED | if a.locked { LOCKED } else { 0 };
        put(e, START, (first, 0));
        e[BLOCKS..].copy_from_slice(&a.blocks.to_le_bytes());
        self.commit(&mut map, &slot, after)
    }

    fn delete(&mut self, path: &[&str]) -> io::Result<()> {
        self.delete_all(&[path.to_vec()]).map_err(|(_, e)| e)
    }

    fn rename(&mut self, from: &[&str], to: &[&str]) -> io::Result<()> {
        self.check_writable()?;
        if from.is_empty() {
            return Err(err(io::ErrorKind::InvalidInput, "the root can't be moved"));
        }
        let (area, mut slot) = self.resolve(from)?;
        let (new_area, name) = self.parent(to)?;
        if new_area != area {
            return Err(err(io::ErrorKind::CrossesDevices, "can't be moved to another directory"));
        }
        let bytes = names::bytes(name)?;
        let old = self.find(area, name).map_err(Damaged::in_directory(&to[..to.len() - 1]))?.filter(|o| (o.sector, o.at) != (slot.sector, slot.at));
        let partition = |s: &Slot| s.attributes().file_type == FileType::Partition;
        if old.as_ref().is_some_and(|o| partition(o) || partition(&slot)) {
            return Err(err(io::ErrorKind::AlreadyExists, "already exists"));
        }
        let freed = self.freed_with(area, old.as_slice())?;
        slot.entry[NAME].copy_from_slice(&names::padded(&bytes));
        self.write_slot(&slot)?;
        if let Some(mut old) = old {
            old.entry[TYPE] = 0;
            self.write_slot(&old)?;
            let mut map = self.map(area)?;
            map.release(&freed);
            map.flush()?;
        }
        Ok(())
    }
}

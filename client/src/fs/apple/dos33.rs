//! DOS 3.3's files on a 5.25 inch disk, and those of an earlier DOS on one with 13 sectors
//! on a track. Only the number of sectors differs.
//!
//! The VTOC, in track 17 sector 0, has the map of free sectors and the place of the
//! catalog. A file's entry in the catalog has the place of its track and sector list,
//! which has the place of each of its sectors.

use std::collections::{BTreeMap, HashSet};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use chrono::NaiveDate;

use super::{
    APPLESOFT, Attributes, BINARY, Catalog, INTEGER_BASIC, Store, TEXT, already_exists, damaged, err, full, le16, not_found, pc, usual_aux,
};
use crate::fs::options::Typed;
use crate::fs::pc::{Incoming, PcFile, To, ToPc};
use crate::fs::{
    self, DateStamp, Device, Directories, Entry, Filesystem, Kind, Only, PathError, Patterns, Rules, Unit, Volume, WrongPath,
};
use crate::stop;

// `mkdir` displays the DOS that the disk has, and `put` and `cp` display this.
const NO_DIRECTORIES: &str = "directories require a ProDOS disk";

const TRACKS: u8 = 35;
const SECTOR: usize = 256;
const CATALOG_TRACK: u8 = 17;
const VTOC: Place = (CATALOG_TRACK, 0);

/// Offsets in the VTOC.
const CATALOG: usize = 0x01;
const RELEASE: usize = 0x03;
const VOLUME: usize = 0x06;
const LIST_LENGTH: usize = 0x27;
const LAST_TRACK: usize = 0x30;
const DIRECTION: usize = 0x31;
const TRACK_COUNT: usize = 0x34;
const SECTOR_COUNT: usize = 0x35;
const MAP: usize = 0x38;

/// The entries in a catalog sector.
const FIRST_ENTRY: usize = 0x0B;
const ENTRY: usize = 35;
const ENTRIES: usize = 7;
const TYPE: usize = 2;
const NAME: std::ops::Range<usize> = 3..33;
const LENGTH: usize = 33;
/// The first byte of an entry whose file was deleted.
const DELETED: u8 = 0xFF;
const LOCKED: u8 = 0x80;

/// The places in a track and sector list.
const OFFSET: usize = 5;
const PAIRS: usize = 0x0C;
const PER_LIST: usize = 122;

/// The types of file, as the letter CATALOG displays, DOS's bit and ProDOS's type. S
/// and the second A and B have ProDOS's types for a user's own files. R has its type
/// for relocatable code.
const TYPES: [(char, u8, u8); 8] = [
    ('T', 0x00, TEXT),
    ('I', 0x01, INTEGER_BASIC),
    ('A', 0x02, APPLESOFT),
    ('B', 0x04, BINARY),
    ('S', 0x08, 0xF2),
    ('R', 0x10, 0xFE),
    ('A', 0x20, 0xF3),
    ('B', 0x40, 0xF4),
];

/// The type of an entry's first byte after its place, by its highest bit as DOS finds it.
fn type_of(b: u8) -> (char, u8, u8) {
    TYPES[(8 - (b & !LOCKED).leading_zeros()) as usize]
}

/// A track and sector.
type Place = (u8, u8);

/// A sector's number, counted from 0 on a disk with `per_track` sectors on a track.
fn number((track, sector): Place, per_track: u8) -> u32 {
    track as u32 * per_track as u32 + sector as u32
}

pub fn vtoc(per_track: u8) -> u32 {
    number(VTOC, per_track)
}

fn place(b: &[u8], at: usize) -> Place {
    (b[at], b[at + 1])
}

fn exists((track, sector): Place, per_track: u8) -> bool {
    track < TRACKS && sector < per_track
}

pub fn is_vtoc(b: &[u8], per_track: u8) -> bool {
    b[TRACK_COUNT] == TRACKS
        && b[SECTOR_COUNT] == per_track
        && le16(b, SECTOR_COUNT + 1) as usize == SECTOR
        && (1..=3).contains(&b[RELEASE])
        && b[CATALOG] != 0
        && exists(place(b, CATALOG), per_track)
}

/// Whether a 16-sector disk has a catalog whose first sector has the place of the next, as DOS puts
/// them on every disk it formats.
pub fn has_catalog<'a>(read: impl Fn(u32) -> &'a [u8]) -> bool {
    let vtoc = read(vtoc(16));
    if !is_vtoc(vtoc, 16) {
        return false;
    }
    let first = place(vtoc, CATALOG);
    first.1 > 0 && place(read(number(first, 16)), 1) == (first.0, first.1 - 1)
}

/// The sectors of an empty disk that aren't zeros, by number: its map and catalog as DOS's
/// own INIT leaves them, but without DOS on it.
pub fn empty(volume: u8, per_track: u8) -> Vec<(u32, Vec<u8>)> {
    let mut vtoc = vec![0; SECTOR];
    (vtoc[CATALOG], vtoc[CATALOG + 1]) = (CATALOG_TRACK, per_track - 1);
    vtoc[RELEASE] = if per_track == 16 { 3 } else { 2 };
    vtoc[VOLUME] = volume;
    vtoc[LIST_LENGTH] = PER_LIST as u8;
    (vtoc[LAST_TRACK], vtoc[DIRECTION]) = (CATALOG_TRACK + 1, 1);
    (vtoc[TRACK_COUNT], vtoc[SECTOR_COUNT]) = (TRACKS, per_track);
    vtoc[SECTOR_COUNT + 1..SECTOR_COUNT + 3].copy_from_slice(&(SECTOR as u16).to_le_bytes());
    let mut map = Map { vtoc, per_track };
    // DOS never uses track 0, whose number is that of an entry that isn't used.
    let free = (1..TRACKS).filter(|&t| t != CATALOG_TRACK).flat_map(|t| (0..per_track).map(move |s| (t, s)));
    free.for_each(|p| map.set(p, true));
    let catalog = (1..per_track).map(|sector| {
        let mut b = vec![0; SECTOR];
        if sector > 1 {
            (b[1], b[2]) = (CATALOG_TRACK, sector - 1);
        }
        (number((CATALOG_TRACK, sector), per_track), b)
    });
    [(number(VTOC, per_track), map.vtoc)].into_iter().chain(catalog).collect()
}

/// An entry in the catalog.
#[derive(Clone)]
struct Slot {
    sector: Place,
    at: usize,
    entry: [u8; ENTRY],
}

impl Slot {
    fn used(&self) -> bool {
        !matches!(self.entry[0], 0 | DELETED)
    }

    fn name(&self) -> String {
        name_of(&self.entry[NAME])
    }

    fn sectors(&self) -> u16 {
        le16(&self.entry, LENGTH)
    }

    fn locked(&self) -> bool {
        self.entry[TYPE] & LOCKED != 0
    }
}

/// The name in an entry, with a character of the same value for each byte. Spaces fill the
/// rest of the 30.
fn name_of(field: &[u8]) -> String {
    let end = field.iter().rposition(|&b| b != 0xA0).map_or(0, |n| n + 1);
    field[..end].iter().map(|&b| b as char).collect()
}

fn field_of(name: &str) -> [u8; 30] {
    let mut f = [0xA0; 30];
    for (b, c) in f.iter_mut().zip(name.chars()) {
        *b = c as u32 as u8;
    }
    f
}

/// The character CATALOG displays for a byte of a name, and whether it's displayed in
/// inverse or flashing. A control character, which isn't displayed, has its letter here.
pub fn glyph(b: u8) -> (char, bool) {
    match b {
        0x00..=0x1F => ((b + 0x40) as char, true),
        0x20..=0x5F => (b as char, true),
        0x60..=0x7F => ((b - 0x40) as char, true),
        0x80..=0x9F => ((b - 0x40) as char, true),
        0xFF => (' ', false),
        _ => ((b & 0x7F) as char, false),
    }
}

pub fn display(name: &str) -> String {
    name.chars().map(|c| glyph(c as u32 as u8).0).collect()
}

/// Whether every character of a name is one a PC displays the same.
pub fn is_plain(name: &str) -> bool {
    name.chars().all(|c| !glyph(c as u32 as u8).1)
}

/// The name on a DOS 3.3 disk for one from an AppleSingle file, which has the top bits set
/// only when it's from one.
pub fn from_other(name: &str) -> String {
    let ascii = name.chars().all(|c| (' '..='~').contains(&c));
    let field: String = if ascii { name.chars().map(|c| (c as u8 | 0x80) as char).collect() } else { name.to_string() };
    field.chars().take(NAME.len()).collect()
}

/// The bytes of a new file's name.
pub fn new_name(typed: &str) -> io::Result<String> {
    let invalid = |why: String| Err(err(io::ErrorKind::InvalidInput, why));
    let name = typed.to_ascii_uppercase();
    match name.chars().next() {
        None => return invalid("a name can't be empty".into()),
        // DOS has the characters after the letters too.
        Some(c) if !('@'..='_').contains(&c) => return invalid("names must start with a letter".into()),
        _ => {}
    }
    if name.chars().count() > NAME.len() {
        return invalid(format!("names can be a maximum of {} characters", NAME.len()));
    }
    if let Some(c) = name.chars().find(|c| *c == ',' || !(' '..='~').contains(c)) {
        return invalid(format!("names can't contain {c}"));
    }
    Ok(name.trim_end().chars().map(|c| (c as u8 | 0x80) as char).collect())
}

pub struct Files {
    store: Store,
    /// The number CATALOG displays, which is in the header of each sector.
    volume: u8,
    per_track: u8,
    /// Set by `end_loops`.
    ending: bool,
}

/// Where the sectors of a file are.
struct Sectors {
    lists: Vec<Place>,
    /// None for a sector a random access text file doesn't have.
    data: Vec<Option<Place>>,
}

impl Sectors {
    fn all(&self) -> impl Iterator<Item = Place> {
        self.lists.iter().copied().chain(self.data.iter().flatten().copied())
    }
}

/// The map of free sectors, in the VTOC.
struct Map {
    vtoc: Vec<u8>,
    per_track: u8,
}

impl Map {
    /// The byte and bit of a sector. A set bit is a free one, and a track's last sector has
    /// the highest.
    fn bit(&self, (track, sector): Place) -> (usize, u8) {
        let bit = 16 - self.per_track + sector;
        let at = MAP + track as usize * 4;
        if bit >= 8 { (at, 1 << (bit - 8)) } else { (at + 1, 1 << bit) }
    }

    fn is_free(&self, p: Place) -> bool {
        let (at, bit) = self.bit(p);
        self.vtoc[at] & bit != 0
    }

    fn set(&mut self, p: Place, free: bool) {
        let (at, bit) = self.bit(p);
        if free { self.vtoc[at] |= bit } else { self.vtoc[at] &= !bit }
    }

    fn free(&self) -> impl Iterator<Item = Place> {
        (0..TRACKS).flat_map(|t| (0..self.per_track).map(move |s| (t, s))).filter(|&p| self.is_free(p))
    }

    /// Takes `count` sectors in the order DOS does: outwards from the last track it used,
    /// away from the catalog's, then on the other side of it. A track's are from its last down.
    fn take(&mut self, count: usize) -> io::Result<Vec<Place>> {
        let up = self.vtoc[DIRECTION] != 0xFF;
        let last = self.vtoc[LAST_TRACK].min(TRACKS - 1);
        let outwards = |up: bool, from: u8| -> Vec<u8> { if up { (from..TRACKS).collect() } else { (1..=from).rev().collect() } };
        let side = |up: bool| outwards(up, if up { CATALOG_TRACK + 1 } else { CATALOG_TRACK - 1 });
        let start = if (last > CATALOG_TRACK) == up && last != CATALOG_TRACK { outwards(up, last) } else { Vec::new() };
        let mut taken = Vec::new();
        let mut seen = HashSet::new();
        for track in [start, side(up), side(!up)].concat().into_iter().filter(|&t| seen.insert(t)) {
            for p in (0..self.per_track).rev().map(|s| (track, s)) {
                if taken.len() == count {
                    break;
                }
                if self.is_free(p) {
                    self.set(p, false);
                    taken.push(p);
                }
            }
        }
        if taken.len() < count {
            return Err(full());
        }
        if let Some(&(track, _)) = taken.last() {
            self.vtoc[LAST_TRACK] = track;
            self.vtoc[DIRECTION] = if track > CATALOG_TRACK { 1 } else { 0xFF };
        }
        Ok(taken)
    }
}

/// `volume` is the number in the disk's sector headers.
pub fn open(dev: Device, volume: u8) -> io::Result<Files> {
    let per_track = super::per_track(&dev.disk);
    Ok(Files { store: Store { dev, paired: false }, volume, per_track, ending: false })
}

/// The sectors of a 13-sector disk that can have no data, when its map can tell them from
/// ones whose data is lost. They are the free ones, and those that DOS 3.2 marks used for
/// itself and doesn't use. None when the map or a file's list is damaged, or a file has a
/// sector that the map has free.
pub fn may_have_no_data(dev: Device) -> io::Result<Option<HashSet<(u16, u16)>>> {
    let files = open(dev, 0)?;
    let map = files.map()?;
    if !is_vtoc(&map.vtoc, files.per_track) {
        return Ok(None);
    }
    for slot in files.files()? {
        if map.is_free(slot.sector) || files.sectors(&slot)?.all().any(|p| map.is_free(p)) {
            return Ok(None);
        }
    }
    let unused = files.read(BOOT).map_or(Vec::new(), |b| unused_by_dos(&b));
    Ok(Some(map.free().chain(unused).map(|(t, s)| (t as u16, s as u16)).collect()))
}

/// The sector with the part of DOS 3.2 that loads the rest, and the table it uses.
const BOOT: Place = (0, 1);
const TABLE: usize = 0xE0;

/// The sectors of tracks 0 to 2 that DOS 3.2 doesn't use, from `boot`. By its own code, DOS
/// is in the first 10 sectors and in the run that the table has: INIT, at $B74A, writes
/// those, and the loader, at $B700, reads the run. One of them on track 0 can have a boot
/// sector for a 16-sector controller in its place. It's listed as bad, because the ROM fails
/// it with OTHER_FORMAT and not NO_DATA. None when a program other than DOS is there, whose
/// table isn't one.
fn unused_by_dos(boot: &[u8]) -> Vec<Place> {
    const FIRST_RUN: u8 = 10;
    const ALL: u8 = 3 * 13;
    let (count, first) = (boot[TABLE], boot[TABLE + 2]);
    // The place in memory of the disk's parameters, for a DOS at the top of 48 KB or of 16 KB.
    let is_dos = matches!(boot[TABLE + 4..][..2], [0xE8, 0xB7 | 0x37]);
    if !is_dos || count == 0 || first < FIRST_RUN || first as u16 + count as u16 > ALL as u16 {
        return Vec::new();
    }
    (FIRST_RUN..ALL).filter(|n| !(first..first + count).contains(n)).map(|n| (n / 13, n % 13)).collect()
}

impl Files {
    fn number(&self, p: Place) -> u32 {
        number(p, self.per_track)
    }

    fn exists(&self, p: Place) -> bool {
        exists(p, self.per_track)
    }

    fn read(&self, p: Place) -> io::Result<Vec<u8>> {
        self.store.read(self.number(p))
    }

    fn map(&self) -> io::Result<Map> {
        let vtoc = self.read(VTOC)?;
        self.store.compare(self.number(VTOC));
        self.store.compare(self.number(place(&vtoc, CATALOG)));
        Ok(Map { vtoc, per_track: self.per_track })
    }

    /// The entries in the catalog, in its order, up to the sector with the first that has
    /// never been used. DOS doesn't look after it.
    fn slots(&self) -> io::Result<Vec<Slot>> {
        let mut slots = Vec::new();
        let mut seen = HashSet::new();
        let mut at = place(&self.read(VTOC)?, CATALOG);
        let mut last = None;
        while at.0 != 0 {
            stop::check()?;
            if !self.exists(at) {
                return Err(damaged("the catalog"));
            }
            if !seen.insert(at) {
                let Some(last) = last.filter(|_| self.ending) else {
                    return Err(damaged("the catalog"));
                };
                let mut b = self.read(last)?;
                b[1..3].fill(0);
                self.store.write_one(self.number(last), b)?;
                break;
            }
            let b = self.read(at)?;
            for n in 0..ENTRIES {
                let from = FIRST_ENTRY + n * ENTRY;
                slots.push(Slot { sector: at, at: from, entry: b[from..from + ENTRY].try_into().expect("an entry") });
            }
            if slots.iter().any(|s| s.entry[0] == 0) {
                break;
            }
            last = Some(at);
            at = place(&b, 1);
        }
        Ok(slots)
    }

    /// The files, up to the first entry that has never been used, as CATALOG displays them.
    fn files(&self) -> io::Result<Vec<Slot>> {
        let slots = self.slots()?;
        Ok(slots.into_iter().take_while(|s| s.entry[0] != 0).filter(Slot::used).collect())
    }

    fn find(&self, path: &[&str]) -> io::Result<Slot> {
        match path {
            [name] => self.files()?.into_iter().find(|s| s.name() == *name).ok_or_else(not_found),
            _ => Err(not_found()),
        }
    }

    fn sectors(&self, slot: &Slot) -> io::Result<Sectors> {
        match self.walk(slot)? {
            (s, false) => Ok(s),
            _ => Err(damaged("the file")),
        }
    }

    /// The same, which stops at a list that loops or isn't on the disk, and leaves out each sector
    /// that isn't, and whether there is one of those.
    fn walk(&self, slot: &Slot) -> io::Result<(Sectors, bool)> {
        let mut s = Sectors { lists: Vec::new(), data: Vec::new() };
        let mut at = place(&slot.entry, 0);
        let mut damaged = false;
        while at.0 != 0 {
            stop::check()?;
            if !self.exists(at) || s.lists.contains(&at) {
                damaged = true;
                break;
            }
            let b = self.read(at)?;
            s.lists.push(at);
            for n in 0..PER_LIST {
                let p = place(&b, PAIRS + n * 2);
                damaged |= !self.exists(p);
                s.data.push((p.0 != 0 && self.exists(p)).then_some(p));
            }
            at = place(&b, 1);
        }
        let end = s.data.iter().rposition(Option::is_some).map_or(0, |n| n + 1);
        s.data.truncate(end);
        Ok((s, damaged))
    }

    /// The sectors that are freed with a file. One whose list loops, or with a link off the disk,
    /// is damaged and can run into another file, so none of its sectors that another file or the
    /// catalog uses is freed. None is freed if another file or the catalog can't be read.
    fn freed_with(&self, slot: &Slot) -> io::Result<Vec<Place>> {
        let (sectors, damaged) = self.walk(slot)?;
        let mut freed: Vec<Place> = sectors.all().collect();
        if damaged {
            let others = || -> io::Result<HashSet<Place>> {
                let mut used = HashSet::from([VTOC]);
                for other in self.files()? {
                    used.insert(other.sector);
                    if (other.sector, other.at) != (slot.sector, slot.at) {
                        used.extend(self.walk(&other)?.0.all());
                    }
                }
                Ok(used)
            };
            match others() {
                Ok(used) => freed.retain(|p| !used.contains(p)),
                Err(_) => freed.clear(),
            }
        }
        Ok(freed)
    }

    /// The first sector of a file's contents, which has the length of a program.
    fn first(&self, slot: &Slot) -> io::Result<Option<Vec<u8>>> {
        let list = self.read(place(&slot.entry, 0)).map_err(|e| match self.exists(place(&slot.entry, 0)) {
            true => e,
            false => damaged("the file"),
        })?;
        match place(&list, PAIRS) {
            (0, _) => Ok(None),
            p if self.exists(p) => self.read(p).map(Some),
            _ => Err(damaged("the file")),
        }
    }

    fn entry(&self, slot: &Slot) -> io::Result<Entry> {
        let (_, _, file_type) = type_of(slot.entry[TYPE]);
        let (mut aux, mut size) = (usual_aux(file_type), slot.sectors().saturating_sub(1) as u64 * SECTOR as u64);
        if let Some(header) = header(file_type) {
            match self.first(slot) {
                Ok(Some(first)) => {
                    size = le16(&first, header - 2) as u64;
                    if file_type == BINARY {
                        aux = le16(&first, 0);
                    }
                }
                Ok(None) => {}
                // Reading the file has this error. The others can still be listed.
                Err(e) if e.kind() == io::ErrorKind::InvalidData => {}
                Err(e) => return Err(e),
            }
        }
        Ok(Entry {
            name: slot.name(),
            kind: Kind::File,
            size,
            attributes: fs::Attributes::Apple(Attributes {
                file_type,
                aux,
                locked: slot.locked(),
                blocks: slot.sectors(),
                created: None,
                modified: None,
            }),
        })
    }

    /// The lines CATALOG displays. Only the low byte of a file's length is in them.
    fn lines(&self, only: Option<&str>) -> io::Result<Vec<String>> {
        let mut lines = vec![format!("DISK VOLUME {:03}", self.volume), String::new()];
        for s in self.files()?.into_iter().filter(|s| only.is_none_or(|o| s.name() == o)) {
            let locked = if s.locked() { '*' } else { ' ' };
            let shown = name_of(&s.entry[NAME]);
            lines.push(format!("{locked}{} {:03} {}", type_of(s.entry[TYPE]).0, s.sectors() & 0xFF, styled(&shown)));
        }
        Ok(lines)
    }

    /// Writes changed bytes of a catalog entry.
    fn write_slot(&self, slot: &Slot) -> io::Result<()> {
        let mut b = self.read(slot.sector)?;
        b[slot.at..slot.at + ENTRY].copy_from_slice(&slot.entry);
        self.store.write_one(self.number(slot.sector), b)
    }

    fn write_map(&self, map: Map) -> io::Result<()> {
        self.store.write_one(self.number(VTOC), map.vtoc)
    }

    /// Marks an entry deleted as DOS does, then its sectors free.
    fn remove(&self, slot: &Slot) -> io::Result<()> {
        let freed = self.freed_with(slot)?;
        let mut s = slot.clone();
        s.entry[NAME.end - 1] = s.entry[0];
        s.entry[0] = DELETED;
        self.write_slot(&s)?;
        self.release(&freed)
    }

    fn release(&self, sectors: &[Place]) -> io::Result<()> {
        let mut map = self.map()?;
        sectors.iter().for_each(|&p| map.set(p, true));
        self.write_map(map)
    }
}

/// A name for a terminal, with the codes that reverse its inverse characters.
fn styled(name: &str) -> String {
    let mut s = String::new();
    let mut reversed = false;
    for (c, r) in name.chars().map(|c| glyph(c as u32 as u8)).chain([('\0', false)]) {
        if r != reversed {
            s += if r { "\x1b[7m" } else { "\x1b[0m" };
            reversed = r;
        }
        if c != '\0' {
            s.push(c);
        }
    }
    s
}

/// The bytes before a program's contents: a binary file's address and length, or a BASIC
/// program's length. None for a file that has only its sectors.
fn header(file_type: u8) -> Option<usize> {
    match file_type {
        BINARY => Some(4),
        APPLESOFT | INTEGER_BASIC => Some(2),
        _ => None,
    }
}

impl Filesystem for Files {
    fn volume(&mut self) -> io::Result<Volume> {
        Ok(Volume {
            name: self.volume.to_string(),
            starts_path: false,
            filesystem: Some(self.dos().name().into()),
            id: None,
            block_size: SECTOR as u32,
            unit: Unit::Sectors,
        })
    }

    fn rules(&self) -> Rules {
        Rules { form: self.dos().name(), keeps_order: true, directories: Directories::None { error: NO_DIRECTORIES.into(), on_pc: true } }
    }

    fn free_blocks(&mut self) -> io::Result<u64> {
        Ok(self.map()?.free().count() as u64)
    }

    fn stat(&mut self, path: &[&str]) -> io::Result<Entry> {
        if path.is_empty() {
            let attributes = fs::Attributes::Apple(Attributes::directory());
            return Ok(Entry { name: String::new(), kind: Kind::Dir, size: 0, attributes });
        }
        let slot = self.find(path)?;
        self.entry(&slot)
    }

    fn end_loops(&mut self, on: bool) {
        self.ending = on;
    }

    fn directory_id(&mut self, dir: &[&str]) -> io::Result<u32> {
        if dir.is_empty() { Ok(0) } else { Err(not_found()) }
    }

    fn list(&mut self, dir: &[&str]) -> io::Result<Vec<Entry>> {
        if !dir.is_empty() {
            return Err(not_found());
        }
        self.files()?.iter().map(|s| self.entry(s)).collect()
    }

    fn on_disk(&mut self, _: &[&str], typed: &str) -> io::Result<String> {
        let want = typed.to_ascii_uppercase();
        let names: Vec<String> = self.files()?.iter().map(Slot::name).collect();
        let typed_as = |n: &&String| display(n).to_ascii_uppercase() == want;
        // One without inverse characters comes before one with them.
        let found = names.iter().filter(typed_as).find(|n| is_plain(n)).or_else(|| names.iter().find(typed_as));
        match found {
            Some(n) => Ok(n.clone()),
            None => new_name(typed),
        }
    }

    fn shown(&self, name: &str) -> String {
        display(name)
    }

    fn is_same(&self, a: &str, b: &str) -> bool {
        a == b
    }

    fn path(&mut self, from: &[&str], typed: &str) -> Result<Vec<String>, WrongPath> {
        let mut path: Vec<String> = from.iter().map(|n| n.to_string()).collect();
        if !typed.is_empty() {
            let name = self.on_disk(from, typed).map_err(|e| WrongPath::new(&path, typed, e))?;
            path.push(name);
        }
        Ok(path)
    }

    fn is_volume(&self, _: &str, _: &str) -> bool {
        false
    }

    fn patterns(&mut self) -> Option<&mut dyn Patterns> {
        None
    }

    fn validate(&mut self) -> Result<(), PathError> {
        Err((Vec::new(), io::ErrorKind::Unsupported.into()))
    }

    fn new_directory(&self, _: &Typed) -> io::Result<fs::Attributes> {
        let now = Some(DateStamp::now());
        Ok(fs::Attributes::Apple(Attributes { created: now, modified: now, ..Attributes::directory() }))
    }

    fn adopt(&self, contents: Vec<u8>, attributes: &fs::Attributes) -> (Vec<u8>, fs::Attributes) {
        pc::adopt(self.dos(), contents, attributes)
    }

    fn pc_directory(&self, name: &str) -> String {
        name.to_string()
    }

    fn to_pc(&self, e: &Entry, to: To, options: &Typed, taken: &mut HashSet<PathBuf>) -> Result<Option<PcFile>, String> {
        Ok(pc::to_pc_file(e, &self.shown(&e.name), to, options, taken))
    }

    fn text(&self, e: &Entry, options: &Typed) -> Result<Option<ToPc>, String> {
        pc::text(e, options)
    }

    fn incoming(&self, path: &Path, name: &str, date: DateStamp, options: &Typed) -> Result<Incoming, String> {
        pc::from_pc_file(self.dos(), path, name, date, options)
    }

    fn listing(&mut self, dir: &[&str], only: Only, _: &str, _: NaiveDate) -> io::Result<Vec<String>> {
        let only = if let Only::Name(name) = only { Some(name) } else { None };
        self.catalog(dir, only)
    }

    fn follow(&mut self, _: &[&str]) -> io::Result<Option<Vec<String>>> {
        Ok(None)
    }

    fn read(&mut self, file: &[&str], to: &mut dyn Write) -> io::Result<()> {
        if file.is_empty() {
            return Err(err(io::ErrorKind::IsADirectory, "is a directory"));
        }
        let slot = self.find(file)?;
        let (_, _, file_type) = type_of(slot.entry[TYPE]);
        let sectors = self.sectors(&slot)?;
        let mut b = Vec::with_capacity(sectors.data.len() * SECTOR);
        for p in &sectors.data {
            stop::check()?;
            match p {
                Some(p) => b.extend(Self::read(self, *p)?),
                None => b.resize(b.len() + SECTOR, 0),
            }
        }
        let contents = match header(file_type) {
            _ if b.is_empty() => &b[..],
            Some(start) => {
                let end = start + le16(&b, start - 2) as usize;
                b.get(start..end).ok_or_else(|| damaged("the file"))?
            }
            // Zeros end a text file.
            None if file_type == TEXT => &b[..b.iter().rposition(|&x| x != 0).map_or(0, |n| n + 1)],
            None => &b[..],
        };
        to.write_all(contents)
    }

    fn create(&mut self, file: &[&str], size: u64, from: &mut dyn Read, attributes: &fs::Attributes) -> io::Result<()> {
        let fs::Attributes::Apple(a) = attributes else { return Err(io::ErrorKind::Unsupported.into()) };
        let [name] = file else { return Err(not_found()) };
        let Some(&(_, bit, _)) = TYPES.iter().find(|t| t.2 == a.file_type) else {
            let shown = super::type_name(a.file_type);
            return Err(err(io::ErrorKind::InvalidInput, format!("{shown} files require a ProDOS disk")));
        };
        let mut contents = Vec::new();
        let length = u16::try_from(size).ok();
        if let Some(header) = header(a.file_type) {
            let length = length.ok_or_else(|| err(io::ErrorKind::FileTooLarge, "is larger than 64 KB"))?;
            if header == 4 {
                contents.extend(a.aux.to_le_bytes());
            }
            contents.extend(length.to_le_bytes());
        }
        from.take(size).read_to_end(&mut contents)?;
        contents.resize(contents.len().next_multiple_of(SECTOR), 0);

        // A text file's sectors of zeros aren't on the disk, but for the last.
        let count = contents.len() / SECTOR;
        let data: Vec<&[u8]> = contents.chunks(SECTOR).collect();
        let hole = |n: usize| a.file_type == TEXT && n + 1 < count && data[n].iter().all(|&b| b == 0);
        let lists = count.div_ceil(PER_LIST).max(1);
        let stored = (0..count).filter(|&n| !hole(n)).count();

        let slots = self.slots()?;
        let old = slots.iter().take_while(|s| s.entry[0] != 0).find(|s| s.used() && s.name() == *name).cloned();
        let old_sectors = old.as_ref().map(|s| self.freed_with(s)).transpose()?;
        let slot = old.clone().or_else(|| slots.into_iter().find(|s| !s.used()));
        let mut slot = slot.ok_or_else(|| err(io::ErrorKind::StorageFull, "the catalog is full"))?;
        let mut map = self.map()?;
        let mut places = map.take(lists + stored)?.into_iter();

        let list_places: Vec<Place> = places.by_ref().take(lists).collect();
        let mut changed: BTreeMap<u32, Vec<u8>> = BTreeMap::new();
        for (n, &at) in list_places.iter().enumerate() {
            let mut list = vec![0; SECTOR];
            if let Some(&(track, sector)) = list_places.get(n + 1) {
                (list[1], list[2]) = (track, sector);
            }
            list[OFFSET..OFFSET + 2].copy_from_slice(&((n * PER_LIST) as u16).to_le_bytes());
            for i in (n * PER_LIST..count.min((n + 1) * PER_LIST)).filter(|&i| !hole(i)) {
                let p = places.next().expect("as many were taken");
                let pair = PAIRS + (i - n * PER_LIST) * 2;
                (list[pair], list[pair + 1]) = p;
                changed.insert(self.number(p), data[i].to_vec());
            }
            changed.insert(self.number(at), list);
        }
        stop::check()?;
        // The file is on the disk before the map, and that before the catalog has it.
        self.store.write(&changed)?;
        self.write_map(map)?;
        (slot.entry[0], slot.entry[1]) = list_places[0];
        slot.entry[TYPE] = bit | if a.locked { LOCKED } else { 0 };
        slot.entry[NAME].copy_from_slice(&field_of(name));
        slot.entry[LENGTH..LENGTH + 2].copy_from_slice(&((lists + stored) as u16).to_le_bytes());
        self.write_slot(&slot)?;
        match old_sectors {
            Some(s) => self.release(&s),
            None => Ok(()),
        }
    }

    fn mkdir(&mut self, _: &[&str], _: &fs::Attributes) -> io::Result<()> {
        Err(err(io::ErrorKind::Unsupported, "directories require a ProDOS disk"))
    }

    fn delete(&mut self, path: &[&str]) -> io::Result<()> {
        if path.is_empty() {
            return Err(err(io::ErrorKind::InvalidInput, "cannot delete the root directory"));
        }
        let slot = self.find(path)?;
        self.remove(&slot)
    }

    fn rename(&mut self, from: &[&str], to: &[&str]) -> io::Result<()> {
        if from.is_empty() {
            return Err(err(io::ErrorKind::InvalidInput, "the root can't be moved"));
        }
        let mut slot = self.find(from)?;
        let [name] = to else { return Err(already_exists()) };
        if from != to
            && let Ok(old) = self.find(to)
        {
            self.remove(&old)?;
        }
        slot.entry[NAME].copy_from_slice(&field_of(name));
        self.write_slot(&slot)
    }
}

impl Catalog for Files {
    fn dos(&self) -> super::Dos {
        if self.per_track == 16 { super::Dos::Dos33 } else { super::Dos::Dos32 }
    }

    fn catalog(&mut self, dir: &[&str], only: Option<&str>) -> io::Result<Vec<String>> {
        if dir.is_empty() { self.lines(only) } else { Err(not_found()) }
    }
}

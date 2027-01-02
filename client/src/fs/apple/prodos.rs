//! ProDOS's files, on a 5.25 inch disk or any disk of 512-byte blocks.
//!
//! A directory is a chain of blocks of 13 entries, and its first entry is about itself. A
//! file's entry has the place of its one block, of a block with the places of up to 256, or
//! of one with the places of up to 128 of those.

use std::cell::Cell;
use std::collections::{BTreeMap, HashSet};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use chrono::{Datelike, NaiveDate, Timelike};

use super::{Attributes, BINARY, Catalog, DIRECTORY, Dos, SECTOR_SIZE, Store, TEXT, already_exists, damaged, err, full, le16, not_found, pc, type_name};
use crate::fs::options::Typed;
use crate::fs::pc::{Incoming, PcFile, To, ToPc};
use crate::fs::{
    self, DateStamp, Device, Directories, Entry, Filesystem, Kind, Only, PathError, Patterns, Rules, Unit, Volume, WrongPath,
};
use crate::stop;

pub const BLOCK: usize = 512;
/// Most blocks read in one call.
const RUN: usize = 128;
/// The first block of the root directory.
pub const ROOT: u32 = 2;

const FIRST_ENTRY: usize = 4;
const ENTRY: usize = 39;
const ENTRIES: usize = 13;

/// Offsets in an entry.
const TYPE: usize = 0x10;
const KEY: usize = 0x11;
const BLOCKS: usize = 0x13;
const END: usize = 0x15;
const CREATED: usize = 0x18;
const ACCESS: usize = 0x1E;
const AUX: usize = 0x1F;
const MODIFIED: usize = 0x21;
const HEADER: usize = 0x25;
/// Those of the first entry of a directory.
const ENTRY_LENGTH: usize = 0x1F;
const PER_BLOCK: usize = 0x20;
const FILE_COUNT: usize = 0x21;
/// The root's map of free blocks and its size, and a subdirectory's own entry.
const MAP: usize = 0x23;
const TOTAL: usize = 0x25;
const PARENT: usize = 0x23;
const PARENT_ENTRY: usize = 0x25;
const PARENT_LENGTH: usize = 0x26;

/// Storage types, the high half of an entry's first byte.
const SEEDLING: u8 = 1;
const SAPLING: u8 = 2;
const TREE: u8 = 3;
const FORKED: u8 = 5;
const SUBDIRECTORY: u8 = 0xD;
const SUBDIRECTORY_HEADER: u8 = 0xE;
const ROOT_HEADER: u8 = 0xF;

/// ACCESS of a file that can be changed: delete, rename, write and read, with the bit for
/// one that hasn't been backed up. A locked file has only the last two.
const UNLOCKED: u8 = 0xE3;
const LOCKED: u8 = 0x21;
/// The root directory's own.
const ROOT_ACCESS: u8 = 0xC3;
const WRITE: u8 = 0x02;

const NAME: usize = 15;
const PER_INDEX: usize = 256;
/// The byte in a subdirectory's header in the place of a file type.
const SUBDIRECTORY_MARK: u8 = 0x75;

pub fn is_root(key: &[u8]) -> bool {
    // A block past the end of a disk is empty.
    let Some(e) = key.get(FIRST_ENTRY..FIRST_ENTRY + ENTRY) else { return false };
    key[..2] == [0, 0] && e[0] >> 4 == ROOT_HEADER && e[0] & 15 != 0 && e[ENTRY_LENGTH] as usize == ENTRY && e[PER_BLOCK] as usize == ENTRIES
}

/// The blocks of an empty volume of `total` blocks that aren't zeros, by number. It has the
/// root directory of four blocks and then the map, as ProDOS's own programs put them.
pub fn empty(name: &str, total: u16, date: DateStamp) -> Vec<(u32, Vec<u8>)> {
    const ROOT_BLOCKS: u32 = 4;
    const FIRST_MAP: u32 = ROOT + ROOT_BLOCKS;
    let mut blocks: Vec<(u32, Vec<u8>)> = (0..ROOT_BLOCKS)
        .map(|n| {
            let mut b = vec![0; BLOCK];
            let (before, after) = (if n > 0 { ROOT + n - 1 } else { 0 }, if n + 1 < ROOT_BLOCKS { ROOT + n + 1 } else { 0 });
            b[..2].copy_from_slice(&(before as u16).to_le_bytes());
            b[2..4].copy_from_slice(&(after as u16).to_le_bytes());
            (ROOT + n, b)
        })
        .collect();
    let mut own = Slot { block: ROOT, n: 0, entry: [0; ENTRY] };
    own.set_name(ROOT_HEADER, name);
    own.entry[CREATED..CREATED + 4].copy_from_slice(&date_bytes(Some(date)));
    own.entry[ACCESS] = ROOT_ACCESS;
    (own.entry[ENTRY_LENGTH], own.entry[PER_BLOCK]) = (ENTRY as u8, ENTRIES as u8);
    own.put16(MAP, FIRST_MAP as u16);
    own.put16(TOTAL, total);
    blocks[0].1[FIRST_ENTRY..FIRST_ENTRY + ENTRY].copy_from_slice(&own.entry);
    let total = total as u32;
    let map_blocks = total.div_ceil(BLOCK as u32 * 8);
    let mut map = Map { first: FIRST_MAP, total, bits: vec![0; map_blocks as usize * BLOCK], changed: BTreeMap::new() };
    (FIRST_MAP + map_blocks..total).for_each(|n| map.bits[n as usize / 8] |= 0x80 >> (n % 8));
    let bits = map.bits.chunks(BLOCK).enumerate().map(|(n, b)| (map.first + n as u32, b.to_vec()));
    blocks.into_iter().chain(bits).collect()
}

/// A date and time. A year up to 39 is in the 2000s.
fn date(b: &[u8]) -> Option<DateStamp> {
    let (day, time) = (le16(b, 0), le16(b, 2));
    let year = (day >> 9) as i32;
    let year = if year < 40 { 2000 + year } else { 1900 + year };
    let date = NaiveDate::from_ymd_opt(year, (day >> 5 & 15) as u32, (day & 31) as u32)?;
    date.and_hms_opt((time >> 8 & 31) as u32, (time & 63) as u32, 0).map(DateStamp::from_local)
}

fn date_bytes(date: Option<DateStamp>) -> [u8; 4] {
    let Some(d) = date.map(DateStamp::to_local) else { return [0; 4] };
    let day = ((d.year() % 100) as u16) << 9 | (d.month() as u16) << 5 | d.day() as u16;
    let time = (d.hour() as u16) << 8 | d.minute() as u16;
    [day.to_le_bytes(), time.to_le_bytes()].concat().try_into().expect("4 bytes")
}

/// Checks a new name. A PC's in lower case is changed to upper case.
pub fn new_name(typed: &str) -> io::Result<String> {
    let invalid = |why: String| Err(err(io::ErrorKind::InvalidInput, why));
    let name = typed.to_ascii_uppercase();
    match name.chars().next() {
        None => return invalid("a name can't be empty".into()),
        Some(c) if !c.is_ascii_uppercase() => return invalid("names must start with a letter".into()),
        _ => {}
    }
    if name.chars().count() > NAME {
        return invalid(format!("names can be a maximum of {NAME} characters"));
    }
    match name.chars().find(|c| !(c.is_ascii_alphanumeric() || *c == '.')) {
        Some(c) => invalid(format!("names can't contain {}", if c == ' ' { "spaces".to_string() } else { c.to_string() })),
        None => Ok(name),
    }
}

/// An entry of a directory, with its place.
#[derive(Clone, Debug)]
struct Slot {
    block: u32,
    /// Its number in the block, from 0.
    n: usize,
    entry: [u8; ENTRY],
}

impl Slot {
    fn at(&self) -> usize {
        FIRST_ENTRY + self.n * ENTRY
    }

    fn storage(&self) -> u8 {
        self.entry[0] >> 4
    }

    fn name(&self) -> String {
        self.entry[1..1 + (self.entry[0] & 15) as usize].iter().map(|&b| (b & 0x7F) as char).collect()
    }

    fn set_name(&mut self, storage: u8, name: &str) {
        self.entry[0] = storage << 4 | name.len() as u8;
        self.entry[1..1 + NAME].fill(0);
        self.entry[1..1 + name.len()].copy_from_slice(name.as_bytes());
    }

    fn key(&self) -> u32 {
        le16(&self.entry, KEY) as u32
    }

    fn end(&self) -> u32 {
        u32::from_le_bytes([self.entry[END], self.entry[END + 1], self.entry[END + 2], 0])
    }

    fn put16(&mut self, at: usize, v: u16) {
        self.entry[at..at + 2].copy_from_slice(&v.to_le_bytes());
    }

    fn to_entry(&self) -> Entry {
        let dir = self.storage() == SUBDIRECTORY;
        Entry {
            name: self.name(),
            kind: if dir { Kind::Dir } else { Kind::File },
            size: if dir { 0 } else { self.end() as u64 },
            attributes: fs::Attributes::Apple(Attributes {
                file_type: self.entry[TYPE],
                aux: le16(&self.entry, AUX),
                locked: self.entry[ACCESS] & WRITE == 0,
                blocks: le16(&self.entry, BLOCKS),
                created: date(&self.entry[CREATED..]),
                modified: date(&self.entry[MODIFIED..]),
            }),
        }
    }
}

/// The map of free blocks. A set bit is a free one.
struct Map {
    first: u32,
    total: u32,
    bits: Vec<u8>,
    changed: BTreeMap<u32, Vec<u8>>,
}

impl Map {
    fn is_free(&self, n: u32) -> bool {
        self.bits[n as usize / 8] & 0x80 >> (n % 8) != 0
    }

    fn set(&mut self, n: u32, free: bool) {
        let (at, bit) = (n as usize / 8, 0x80 >> (n % 8));
        if at < self.bits.len() {
            if free { self.bits[at] |= bit } else { self.bits[at] &= !bit }
            let block = at / BLOCK;
            self.changed.insert(self.first + block as u32, self.bits[block * BLOCK..][..BLOCK].to_vec());
        }
    }

    fn free(&self) -> u32 {
        (0..self.total).filter(|&n| self.is_free(n)).count() as u32
    }

    /// The first free blocks, in the order ProDOS uses them.
    fn take(&mut self, count: usize) -> io::Result<Vec<u32>> {
        let found: Vec<u32> = (0..self.total).filter(|&n| self.is_free(n)).take(count).collect();
        if found.len() < count {
            return Err(full());
        }
        found.iter().for_each(|&n| self.set(n, false));
        Ok(found)
    }
}

pub struct Files {
    store: Store,
    /// Set by `end_loops`.
    ending: bool,
}

/// The volume on a disk whose blocks are `dev`'s, or are each two sectors of a 5.25 inch
/// disk.
pub fn open(dev: Device) -> io::Result<Files> {
    let paired = dev.block_size() != BLOCK;
    let files = Files { store: Store { dev, paired }, ending: false };
    match is_root(&files.store.read(ROOT)?) {
        true => Ok(files),
        false => Err(damaged("the root directory")),
    }
}

/// The blocks of a file.
struct Blocks {
    index: Vec<u32>,
    /// None for a block of zeros that isn't on the disk.
    data: Vec<Option<u32>>,
}

/// The block number at place `n` in an index block, or None for 0.
fn indexed(b: &[u8], n: usize) -> Option<u32> {
    let block = b[n] as u32 | (b[n + PER_INDEX] as u32) << 8;
    (block != 0).then_some(block)
}

impl Files {
    fn total(&self) -> io::Result<u32> {
        Ok(le16(&self.store.read(ROOT)?, FIRST_ENTRY + TOTAL) as u32)
    }

    fn map(&self) -> io::Result<Map> {
        let root = self.store.read(ROOT)?;
        let (first, total) = (le16(&root, FIRST_ENTRY + MAP) as u32, le16(&root, FIRST_ENTRY + TOTAL) as u32);
        let mut bits = Vec::new();
        for n in 0..total.div_ceil(BLOCK as u32 * 8) {
            bits.extend(self.store.read(first + n)?);
        }
        self.store.compare(first);
        self.store.compare(ROOT);
        Ok(Map { first, total, bits, changed: BTreeMap::new() })
    }

    /// The blocks of the directory that starts at `key`.
    fn chain(&self, key: u32) -> io::Result<Vec<u32>> {
        let mut blocks = Vec::new();
        let mut seen = HashSet::new();
        let mut at = key;
        while at != 0 {
            stop::check()?;
            if at >= self.total()?.max(ROOT + 1) {
                return Err(damaged("the directory"));
            }
            if !seen.insert(at) {
                if !self.ending {
                    return Err(damaged("the directory"));
                }
                let last = *blocks.last().expect("the chain has the block it comes back to");
                let mut b = self.store.read(last)?;
                b[2..4].fill(0);
                self.store.write_one(last, b)?;
                break;
            }
            blocks.push(at);
            at = le16(&self.store.read(at)?, 2) as u32;
        }
        // A directory entry with no key block.
        if blocks.is_empty() {
            return Err(damaged("the directory"));
        }
        Ok(blocks)
    }

    /// Every entry of a directory but its own, used or not.
    fn slots(&self, key: u32) -> io::Result<Vec<Slot>> {
        let mut slots = Vec::new();
        for block in self.chain(key)? {
            let b = self.store.read(block)?;
            for n in 0..ENTRIES {
                let at = FIRST_ENTRY + n * ENTRY;
                slots.push(Slot { block, n, entry: b[at..at + ENTRY].try_into().expect("an entry") });
            }
        }
        slots.remove(0);
        Ok(slots)
    }

    fn files(&self, key: u32) -> io::Result<Vec<Slot>> {
        let mut slots = self.slots(key)?;
        slots.retain(|s| s.storage() != 0);
        Ok(slots)
    }

    fn find_in(&self, key: u32, name: &str) -> io::Result<Slot> {
        self.files(key)?.into_iter().find(|s| s.name().eq_ignore_ascii_case(name)).ok_or_else(not_found)
    }

    /// The first block of a directory.
    fn directory(&self, path: &[&str]) -> io::Result<u32> {
        path.iter().try_fold(ROOT, |key, name| {
            let s = self.find_in(key, name)?;
            match s.storage() {
                SUBDIRECTORY => Ok(s.key()),
                _ => Err(err(io::ErrorKind::NotADirectory, format!("{} is not a directory", s.name()))),
            }
        })
    }

    fn find(&self, path: &[&str]) -> io::Result<Slot> {
        let (name, dir) = path.split_last().ok_or_else(not_found)?;
        self.find_in(self.directory(dir)?, name)
    }

    fn blocks(&self, slot: &Slot) -> io::Result<Blocks> {
        match self.walk_blocks(slot)? {
            (blocks, false) => Ok(blocks),
            _ => Err(damaged("the file")),
        }
    }

    /// The same, which leaves out the blocks that aren't on the disk, and whether there is one.
    fn walk_blocks(&self, slot: &Slot) -> io::Result<(Blocks, bool)> {
        let count = (slot.end() as usize).div_ceil(BLOCK);
        let total = self.total()?;
        let off = Cell::new(false);
        let check = |n: Option<u32>| {
            off.set(off.get() || n.is_some_and(|n| n >= total));
            n.filter(|&n| n < total)
        };
        let mut blocks = Blocks { index: Vec::new(), data: Vec::new() };
        let mut index = |key: Option<u32>, data: &mut Vec<Option<u32>>| -> io::Result<()> {
            let Some(key) = check(key) else {
                data.resize(data.len() + PER_INDEX, None);
                return Ok(());
            };
            blocks.index.push(key);
            let b = self.store.read(key)?;
            data.extend((0..PER_INDEX).map(|n| check(indexed(&b, n))));
            Ok(())
        };
        let mut data = Vec::new();
        match slot.storage() {
            SEEDLING => data.push(check(Some(slot.key()))),
            SAPLING => index(Some(slot.key()), &mut data)?,
            TREE => {
                if let Some(master) = check(Some(slot.key())) {
                    let b = self.store.read(master)?;
                    for n in 0..count.div_ceil(PER_INDEX).min(PER_INDEX / 2) {
                        index(indexed(&b, n), &mut data)?;
                    }
                    blocks.index.push(master);
                }
            }
            FORKED => return Err(err(io::ErrorKind::Unsupported, "has a resource fork, which isn't supported")),
            _ => return Err(err(io::ErrorKind::Unsupported, "is a Pascal area, which isn't supported")),
        }
        // Blocks after the end can still be the file's, for `delete` to free.
        while data.len() > count && data.last() == Some(&None) {
            data.pop();
        }
        blocks.data = data;
        Ok((blocks, off.get()))
    }

    /// The blocks that are freed with a file. One with a link off the disk is damaged and can run
    /// into another file, so none of its blocks that the volume still uses is freed. None is freed
    /// if the volume can't all be read.
    fn freed_with(&self, slot: &Slot) -> io::Result<Vec<u32>> {
        let (b, damaged) = self.walk_blocks(slot)?;
        let mut freed: Vec<u32> = b.index.into_iter().chain(b.data.into_iter().flatten()).collect();
        if damaged {
            match self.used_blocks(slot) {
                Ok(used) => freed.retain(|n| !used.contains(n)),
                Err(_) => freed.clear(),
            }
        }
        Ok(freed)
    }

    /// The blocks of the boot code, the map, every directory and every file but `without`.
    fn used_blocks(&self, without: &Slot) -> io::Result<HashSet<u32>> {
        let root = self.store.read(ROOT)?;
        let (map, total) = (le16(&root, FIRST_ENTRY + MAP) as u32, self.total()?);
        let mut used: HashSet<u32> = (0..ROOT).chain(map..map + total.div_ceil(BLOCK as u32 * 8)).collect();
        let mut dirs = vec![ROOT];
        while let Some(key) = dirs.pop() {
            if !used.insert(key) {
                continue;
            }
            used.extend(self.chain(key)?);
            for s in self.files(key)? {
                if (s.block, s.n) == (without.block, without.n) {
                    continue;
                }
                if s.storage() == SUBDIRECTORY {
                    dirs.push(s.key());
                } else {
                    let (b, _) = self.walk_blocks(&s)?;
                    used.extend(b.index.into_iter().chain(b.data.into_iter().flatten()));
                }
            }
        }
        Ok(used)
    }

    /// Writes an entry. On a 5.25 inch disk one of a block's entries is in both of its
    /// sectors, and they can be written in either order. The entry isn't in use while they
    /// differ.
    fn write_slot(&self, slot: &Slot) -> io::Result<()> {
        let mut b = self.store.read(slot.block)?;
        let (at, end) = (slot.at(), slot.at() + ENTRY);
        let split = self.store.paired
            && (at + 1..end).contains(&SECTOR_SIZE)
            && b[at..SECTOR_SIZE] != slot.entry[..SECTOR_SIZE - at]
            && b[SECTOR_SIZE..end] != slot.entry[SECTOR_SIZE - at..];
        if split {
            if b[at] != 0 {
                b[at] = 0;
                self.store.write_one(slot.block, b.clone())?;
            }
            b[SECTOR_SIZE..end].copy_from_slice(&slot.entry[SECTOR_SIZE - at..]);
            self.store.write_one(slot.block, b.clone())?;
        }
        b[at..end].copy_from_slice(&slot.entry);
        self.store.write_one(slot.block, b)
    }

    /// Adds `by` to the count of files in a directory's own entry.
    fn count(&self, key: u32, by: i32) -> io::Result<()> {
        let mut b = self.store.read(key)?;
        let at = FIRST_ENTRY + FILE_COUNT;
        let n = (le16(&b, at) as i32 + by).max(0) as u16;
        b[at..at + 2].copy_from_slice(&n.to_le_bytes());
        self.store.write_one(key, b)
    }

    /// An entry of a directory for a new file. One is added to a subdirectory that is full,
    /// whose own entry is in the directory above.
    fn free_slot(&self, key: u32) -> io::Result<Slot> {
        if let Some(s) = self.slots(key)?.into_iter().find(|s| s.storage() == 0) {
            return Ok(s);
        }
        if key == ROOT {
            return Err(err(io::ErrorKind::StorageFull, "the directory is full"));
        }
        let last = *self.chain(key)?.last().expect("a directory has a block");
        let mut map = self.map()?;
        let new = map.take(1)?[0];
        let mut b = vec![0; BLOCK];
        b[..2].copy_from_slice(&(last as u16).to_le_bytes());
        self.store.write_one(new, b)?;
        self.store.write(&map.changed)?;
        let header = self.store.read(key)?;
        let own = &header[FIRST_ENTRY..];
        let (parent, n) = (le16(own, PARENT) as u32, own[PARENT_ENTRY] as usize);
        let mut b = self.store.read(last)?;
        b[2..4].copy_from_slice(&(new as u16).to_le_bytes());
        self.store.write_one(last, b)?;
        let b = self.store.read(parent)?;
        let n = n.checked_sub(1).filter(|n| *n < ENTRIES).ok_or_else(|| damaged("the directory"))?;
        let at = FIRST_ENTRY + n * ENTRY;
        let mut slot = Slot { block: parent, n, entry: b[at..at + ENTRY].try_into().expect("an entry") };
        slot.put16(BLOCKS, le16(&slot.entry, BLOCKS) + 1);
        let end = slot.end() + BLOCK as u32;
        slot.entry[END..END + 3].copy_from_slice(&end.to_le_bytes()[..3]);
        self.write_slot(&slot)?;
        Ok(Slot { block: new, n: 0, entry: [0; ENTRY] })
    }

    fn release(&self, blocks: impl IntoIterator<Item = u32>) -> io::Result<()> {
        let mut map = self.map()?;
        blocks.into_iter().for_each(|n| map.set(n, true));
        self.store.write(&map.changed)
    }

    fn remove(&self, slot: &Slot, key: u32) -> io::Result<()> {
        let blocks: Vec<u32> = match slot.storage() {
            SUBDIRECTORY => self.chain(slot.key())?,
            _ => self.freed_with(slot)?,
        };
        let mut s = slot.clone();
        s.entry[0] = 0;
        self.write_slot(&s)?;
        self.count(key, -1)?;
        self.release(blocks)
    }

    fn attributes(&self, a: &fs::Attributes) -> io::Result<Attributes> {
        match a {
            fs::Attributes::Apple(a) => Ok(a.clone()),
            _ => Err(io::ErrorKind::Unsupported.into()),
        }
    }

    /// Fills in the parts of an entry that every new one has.
    fn describe(slot: &mut Slot, a: &Attributes, key: u32, blocks: usize, end: u32, dir: u32) {
        slot.entry[TYPE] = a.file_type;
        slot.put16(KEY, key as u16);
        slot.put16(BLOCKS, blocks as u16);
        slot.entry[END..END + 3].copy_from_slice(&end.to_le_bytes()[..3]);
        slot.entry[CREATED..CREATED + 4].copy_from_slice(&date_bytes(a.created.or(a.modified)));
        slot.entry[CREATED + 4..ACCESS].fill(0);
        slot.entry[ACCESS] = if a.locked { LOCKED } else { UNLOCKED };
        slot.put16(AUX, a.aux);
        slot.entry[MODIFIED..MODIFIED + 4].copy_from_slice(&date_bytes(a.modified));
        slot.put16(HEADER, dir as u16);
    }
}

impl Filesystem for Files {
    fn volume(&mut self) -> io::Result<Volume> {
        let b = self.store.read(ROOT)?;
        let own = Slot { block: ROOT, n: 0, entry: b[FIRST_ENTRY..FIRST_ENTRY + ENTRY].try_into().expect("an entry") };
        Ok(Volume {
            name: own.name(),
            starts_path: true,
            filesystem: Some(Dos::ProDos.name().into()),
            id: None,
            block_size: BLOCK as u32,
            unit: Unit::Blocks,
        })
    }

    fn rules(&self) -> Rules {
        Rules { form: Dos::ProDos.name(), keeps_order: true, directories: Directories::Any }
    }

    fn free_blocks(&mut self) -> io::Result<u64> {
        Ok(self.map()?.free() as u64)
    }

    fn stat(&mut self, path: &[&str]) -> io::Result<Entry> {
        if path.is_empty() {
            let attributes = fs::Attributes::Apple(Attributes::directory());
            return Ok(Entry { name: String::new(), kind: Kind::Dir, size: 0, attributes });
        }
        Ok(self.find(path)?.to_entry())
    }

    fn end_loops(&mut self, on: bool) {
        self.ending = on;
    }

    fn directory_id(&mut self, dir: &[&str]) -> io::Result<u32> {
        self.directory(dir)
    }

    fn list(&mut self, dir: &[&str]) -> io::Result<Vec<Entry>> {
        Ok(self.files(self.directory(dir)?)?.iter().map(Slot::to_entry).collect())
    }

    fn on_disk(&mut self, dir: &[&str], typed: &str) -> io::Result<String> {
        match self.find_in(self.directory(dir)?, typed) {
            Ok(s) => Ok(s.name()),
            Err(e) if e.kind() == io::ErrorKind::NotFound => new_name(typed),
            Err(e) => Err(e),
        }
    }

    fn shown(&self, name: &str) -> String {
        name.to_string()
    }

    fn is_same(&self, a: &str, b: &str) -> bool {
        a.to_lowercase() == b.to_lowercase()
    }

    fn path(&mut self, from: &[&str], typed: &str) -> Result<Vec<String>, WrongPath> {
        fs::split(from, typed)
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
        if slot.storage() == SUBDIRECTORY {
            return Err(err(io::ErrorKind::IsADirectory, "is a directory"));
        }
        let mut left = slot.end() as usize;
        let blocks = self.blocks(&slot)?.data;
        let mut i = 0;
        while i < blocks.len() && left > 0 {
            stop::check()?;
            let mut run = 1;
            let b = match blocks[i] {
                Some(n) => {
                    while run < RUN && run * BLOCK < left && blocks.get(i + run) == Some(&Some(n + run as u32)) {
                        run += 1;
                    }
                    self.store.read_run(n, run)?
                }
                None => vec![0; BLOCK],
            };
            let size = b.len().min(left);
            to.write_all(&b[..size])?;
            left -= size;
            i += run;
        }
        match left {
            0 => Ok(()),
            _ => Err(damaged("the file")),
        }
    }

    fn create(&mut self, file: &[&str], size: u64, from: &mut dyn Read, attributes: &fs::Attributes) -> io::Result<()> {
        const LARGEST: u64 = 0xFF_FFFF;
        let a = self.attributes(attributes)?;
        let (name, dir) = file.split_last().ok_or_else(already_exists)?;
        let name = new_name(name)?;
        let key = self.directory(dir)?;
        if size > LARGEST {
            return Err(err(io::ErrorKind::FileTooLarge, "is larger than 16 MB"));
        }
        let mut contents = Vec::new();
        from.take(size).read_to_end(&mut contents)?;
        let end = contents.len() as u32;
        contents.resize(contents.len().next_multiple_of(BLOCK).max(BLOCK), 0);
        let data: Vec<&[u8]> = contents.chunks(BLOCK).collect();
        // A text file's blocks of zeros aren't on the disk, but for the first and last.
        let hole = |n: usize| a.file_type == TEXT && n > 0 && n + 1 < data.len() && data[n].iter().all(|&b| b == 0);
        let stored = (0..data.len()).filter(|&n| !hole(n)).count();
        let (storage, indexes) = match data.len() {
            1 => (SEEDLING, 0),
            2..=PER_INDEX => (SAPLING, 1),
            n => (TREE, n.div_ceil(PER_INDEX) + 1),
        };

        let old = match self.find_in(key, &name) {
            Ok(s) => Some((self.freed_with(&s)?, s)),
            Err(e) if e.kind() == io::ErrorKind::NotFound => None,
            Err(e) => return Err(e),
        };
        let mut map = self.map()?;
        // A full subdirectory requires another block, taken when its entry is.
        let mut places = map.take(stored + indexes)?.into_iter();
        let index_places: Vec<u32> = places.by_ref().take(indexes).collect();
        let mut changed: BTreeMap<u32, Vec<u8>> = BTreeMap::new();
        let mut at = Vec::new();
        for (n, d) in data.iter().enumerate() {
            at.push(match hole(n) {
                true => 0,
                false => {
                    let p = places.next().expect("as many were taken");
                    changed.insert(p, d.to_vec());
                    p
                }
            });
        }
        let index = |blocks: &[u32]| {
            let mut b = vec![0; BLOCK];
            for (n, p) in blocks.iter().enumerate() {
                (b[n], b[n + PER_INDEX]) = (*p as u8, (p >> 8) as u8);
            }
            b
        };
        let first = match storage {
            SEEDLING => at[0],
            SAPLING => {
                changed.insert(index_places[0], index(&at));
                index_places[0]
            }
            _ => {
                let (master, rest) = index_places.split_first().expect("a tree has a master index");
                for (p, blocks) in rest.iter().zip(at.chunks(PER_INDEX)) {
                    changed.insert(*p, index(blocks));
                }
                changed.insert(*master, index(rest));
                *master
            }
        };
        stop::check()?;
        // The file is on the disk before the map, and that before the directory has it.
        self.store.write(&changed)?;
        self.store.write(&map.changed)?;
        let slot = match &old {
            Some((_, s)) => Ok(s.clone()),
            None => self.free_slot(key),
        };
        let mut slot = match slot {
            Ok(s) => s,
            Err(e) => {
                self.release(changed.into_keys())?;
                return Err(e);
            }
        };
        slot.set_name(storage, &name);
        Self::describe(&mut slot, &a, first, stored + indexes, end, key);
        self.write_slot(&slot)?;
        match old {
            Some((freed, _)) => self.release(freed),
            None => self.count(key, 1),
        }
    }

    fn mkdir(&mut self, dir: &[&str], attributes: &fs::Attributes) -> io::Result<()> {
        let mut a = self.attributes(attributes)?;
        a.file_type = DIRECTORY;
        a.aux = 0;
        let Some((name, above)) = dir.split_last() else { return Err(already_exists()) };
        let name = new_name(name)?;
        let parent = self.directory(above)?;
        if self.find_in(parent, &name).is_ok() {
            return Err(already_exists());
        }
        let mut slot = self.free_slot(parent)?;
        let mut map = self.map()?;
        let key = map.take(1)?[0];
        let mut own = Slot { block: key, n: 0, entry: [0; ENTRY] };
        own.set_name(SUBDIRECTORY_HEADER, &name);
        own.entry[TYPE] = SUBDIRECTORY_MARK;
        own.entry[CREATED..CREATED + 4].copy_from_slice(&date_bytes(a.created));
        own.entry[ACCESS] = UNLOCKED;
        own.entry[ENTRY_LENGTH] = ENTRY as u8;
        own.entry[PER_BLOCK] = ENTRIES as u8;
        own.put16(PARENT, slot.block as u16);
        own.entry[PARENT_ENTRY] = slot.n as u8 + 1;
        own.entry[PARENT_LENGTH] = ENTRY as u8;
        let mut b = vec![0; BLOCK];
        b[FIRST_ENTRY..FIRST_ENTRY + ENTRY].copy_from_slice(&own.entry);
        self.store.write_one(key, b)?;
        self.store.write(&map.changed)?;
        slot.set_name(SUBDIRECTORY, &name);
        Self::describe(&mut slot, &a, key, 1, BLOCK as u32, parent);
        self.write_slot(&slot)?;
        self.count(parent, 1)
    }

    fn delete(&mut self, path: &[&str]) -> io::Result<()> {
        let Some((_, dir)) = path.split_last() else {
            return Err(err(io::ErrorKind::InvalidInput, "cannot delete the root directory"));
        };
        let slot = self.find(path)?;
        if slot.storage() == SUBDIRECTORY && !self.files(slot.key())?.is_empty() {
            return Err(err(io::ErrorKind::DirectoryNotEmpty, "directory not empty"));
        }
        self.remove(&slot, self.directory(dir)?)
    }

    fn rename(&mut self, from: &[&str], to: &[&str]) -> io::Result<()> {
        if from.is_empty() {
            return Err(err(io::ErrorKind::InvalidInput, "the root can't be moved"));
        }
        let slot = self.find(from)?;
        let (name, dir) = to.split_last().ok_or_else(already_exists)?;
        let name = new_name(name)?;
        if to.len() > from.len() && from.iter().zip(to).all(|(a, b)| a.eq_ignore_ascii_case(b)) {
            return Err(err(io::ErrorKind::InvalidInput, "a directory can't be moved into itself"));
        }
        let (old_key, key) = (self.directory(&from[..from.len() - 1])?, self.directory(dir)?);
        match self.find_in(key, &name) {
            Ok(s) if (s.block, s.n) == (slot.block, slot.n) => {}
            Ok(s) if s.storage() == SUBDIRECTORY || slot.storage() == SUBDIRECTORY => return Err(already_exists()),
            Ok(s) => self.remove(&s, key)?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        let mut new = slot.clone();
        if key != old_key {
            let place = self.free_slot(key)?;
            (new.block, new.n) = (place.block, place.n);
            new.put16(HEADER, key as u16);
        }
        new.set_name(slot.storage(), &name);
        self.write_slot(&new)?;
        if key != old_key {
            self.count(key, 1)?;
            let mut gone = slot.clone();
            gone.entry[0] = 0;
            self.write_slot(&gone)?;
            self.count(old_key, -1)?;
        }
        if slot.storage() != SUBDIRECTORY {
            return Ok(());
        }
        // A subdirectory's own entry has its name and the place of the one above.
        let b = self.store.read(slot.key())?;
        let mut own = Slot { block: slot.key(), n: 0, entry: b[FIRST_ENTRY..FIRST_ENTRY + ENTRY].try_into().expect("an entry") };
        own.set_name(SUBDIRECTORY_HEADER, &name);
        own.put16(PARENT, new.block as u16);
        own.entry[PARENT_ENTRY] = new.n as u8 + 1;
        self.write_slot(&own)
    }
}

impl Catalog for Files {
    fn dos(&self) -> Dos {
        Dos::ProDos
    }

    /// The lines BASIC.SYSTEM's CATALOG displays, in 80 columns.
    fn catalog(&mut self, dir: &[&str], only: Option<&str>) -> io::Result<Vec<String>> {
        let key = self.directory(dir)?;
        let title = match dir.last() {
            Some(name) => name.to_string(),
            None => format!("/{}", self.volume()?.name),
        };
        let mut lines = vec![
            title,
            String::new(),
            " NAME           TYPE  BLOCKS  MODIFIED         CREATED          ENDFILE SUBTYPE".into(),
            String::new(),
        ];
        for s in self.files(key)?.into_iter().filter(|s| only.is_none_or(|o| s.name().eq_ignore_ascii_case(o))) {
            let e = s.to_entry();
            let fs::Attributes::Apple(a) = &e.attributes else { unreachable!("an Apple file") };
            let locked = if a.locked { '*' } else { ' ' };
            let subtype = match a.file_type {
                BINARY => format!(" A=${:04X}", a.aux),
                TEXT => format!(" R={:>5}", a.aux),
                _ => String::new(),
            };
            let line = format!(
                "{locked}{:<15} {:<3} {:>7}  {}  {} {:>8}{subtype}",
                e.name,
                type_name(a.file_type),
                a.blocks,
                shown(a.modified),
                shown(a.created),
                s.end(),
            );
            lines.push(line.trim_end().to_string());
        }
        let (free, total) = (self.map()?.free(), self.total()?);
        lines.push(String::new());
        lines.push(format!("BLOCKS FREE:{free:>5}     BLOCKS USED:{:>5}     TOTAL BLOCKS:{total:>5}", total - free));
        Ok(lines)
    }
}

/// A date as CATALOG displays it, for example `13-FEB-18  9:09`.
fn shown(d: Option<DateStamp>) -> String {
    match d.map(DateStamp::to_local) {
        Some(d) => format!("{} {:>2}:{:02}", d.format("%e-%b-%y").to_string().to_uppercase(), d.hour(), d.minute()),
        None => format!("{:<15}", "<NO DATE>"),
    }
}


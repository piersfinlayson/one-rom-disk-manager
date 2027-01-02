//! Apple II disks: DOS 3.3 and ProDOS.
//!
//! A file has a ProDOS type and its auxiliary type on both, so a file keeps them when it
//! is copied from one to the other.

#[cfg(test)]
mod disk_tests;
mod dos;
pub mod dos33;
pub mod pc;
pub mod prodos;
#[cfg(all(test, unix))]
mod tests;
mod volume;

pub use dos::DOS;
#[cfg(test)]
#[cfg(all(test, unix))]
pub use dos::{DOS33, PRODOS};

use std::collections::BTreeMap;
use std::io;

use super::{Change, DateStamp, Device, FileAttributes, Unusable};
use crate::disk::Disk;
use crate::layout::apple::{PRODOS_ORDER, SECTOR_SIZE, SECTORS};

fn err(kind: io::ErrorKind, msg: impl Into<String>) -> io::Error {
    io::Error::new(kind, msg.into())
}

fn damaged(what: &str) -> io::Error {
    err(io::ErrorKind::InvalidData, format!("{what} is damaged"))
}

fn full() -> io::Error {
    err(io::ErrorKind::StorageFull, "the volume is full")
}

fn not_found() -> io::Error {
    err(io::ErrorKind::NotFound, "not found")
}

fn already_exists() -> io::Error {
    err(io::ErrorKind::AlreadyExists, "already exists")
}

fn le16(b: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([b[at], b[at + 1]])
}

/// Which DOS a disk has.
#[derive(Clone, Copy, Debug, PartialEq)]
#[allow(clippy::enum_variant_names)]
pub enum Dos {
    Dos33,
    /// Any DOS before 3.3, on a disk with 13 sectors on a track.
    Dos32,
    ProDos,
}

impl Dos {
    /// Its name in messages.
    pub fn name(self) -> &'static str {
        match self {
            Dos::Dos33 => "DOS 3.3",
            Dos::Dos32 => "DOS 3.2",
            Dos::ProDos => "ProDOS",
        }
    }

    /// Whether it has DOS 3.3's files, or those of an earlier DOS, and not ProDOS's.
    pub fn is_dos3(self) -> bool {
        self != Dos::ProDos
    }
}

/// The types of file that a PC file name or a rule of the client's depends on.
pub const TEXT: u8 = 0x04;
pub const BINARY: u8 = 0x06;
pub const DIRECTORY: u8 = 0x0F;
pub const INTEGER_BASIC: u8 = 0xFA;
pub const APPLESOFT: u8 = 0xFC;
pub const SYSTEM: u8 = 0xFF;

/// A file's attributes in its directory entry.
#[derive(Clone, Debug, PartialEq)]
pub struct Attributes {
    /// ProDOS's file type.
    pub file_type: u8,
    /// Its auxiliary type: a program's address, or the length of a text file's records.
    pub aux: u16,
    pub locked: bool,
    /// The sectors or blocks it uses.
    pub blocks: u16,
    /// None on a DOS 3.3 disk, and for a file without one.
    pub created: Option<DateStamp>,
    pub modified: Option<DateStamp>,
}

impl Attributes {
    /// The attributes of a new file.
    pub fn new(file_type: u8, aux: u16, date: DateStamp) -> Self {
        Self { file_type, aux, locked: false, blocks: 0, created: Some(date), modified: Some(date) }
    }
}

impl FileAttributes for Attributes {
    fn date(&self) -> Option<DateStamp> {
        self.modified
    }

    fn protection(&self, _: Change) -> Option<&'static str> {
        self.locked.then_some("locked")
    }

    fn not_copied(&self) -> Option<Unusable> {
        None
    }

    fn not_deleted(&self) -> Option<Unusable> {
        None
    }
}

/// The value the auxiliary type of a file normally has. A PC file's name has only
/// another one.
pub fn usual_aux(file_type: u8) -> u16 {
    match file_type {
        APPLESOFT => 0x0801,
        SYSTEM => 0x2000,
        _ => 0,
    }
}

/// The DOS an Apple II disk has. None for any other.
pub fn dos_of(disk: &Disk) -> io::Result<Option<Dos>> {
    let read = |n: u64| disk.read(n * SECTOR_SIZE as u64, SECTOR_SIZE);
    let floppy = disk.sector_size() == SECTOR_SIZE;
    let per_track = per_track(disk);
    if floppy && dos33::is_vtoc(&read(dos33::vtoc(per_track) as u64)?, per_track) {
        return Ok(Some(if per_track == 16 { Dos::Dos33 } else { Dos::Dos32 }));
    }
    if per_track != 16 {
        return Ok(None);
    }
    let key = match floppy {
        true => block_sectors(prodos::ROOT).map(|n| read(n as u64)).into_iter().collect::<io::Result<Vec<_>>>()?.concat(),
        false => disk.read(prodos::ROOT as u64 * prodos::BLOCK as u64, prodos::BLOCK)?,
    };
    Ok(prodos::is_root(&key).then_some(Dos::ProDos))
}

/// The first sector of the disk's map and of its directory, for either DOS. None for a
/// disk that can't be read.
pub fn marks(disk: &Disk) -> Option<Vec<u8>> {
    let size = disk.sector_size();
    let per_track = per_track(disk);
    let vtoc = disk.read(dos33::vtoc(per_track) as u64 * size as u64, size).ok()?;
    // A 13-sector disk can't have ProDOS, and its first track can have a sector without
    // data.
    if per_track != 16 {
        return Some(vtoc);
    }
    disk.read(0, 16 * size).ok().map(|start| [vtoc, start].concat())
}

/// The sectors on a track of a 5.25 inch disk.
pub fn per_track(disk: &Disk) -> u8 {
    disk.layout().map_or(SECTORS as u8, |l| l.longest_track() as u8)
}

/// Whether an image of a 5.25 inch disk that should be in DOS 3.3's order is in ProDOS's.
/// The directory of either DOS is found in only one of them.
pub fn is_in_prodos_order(image: &[u8]) -> bool {
    let sector = |n: u32| &image[n as usize * SECTOR_SIZE..][..SECTOR_SIZE];
    // The place in the image of each sector, for one in ProDOS's order.
    let moved = |n: u32| {
        let at = PRODOS_ORDER.iter().position(|&s| s as u32 == n % SECTORS as u32).expect("every sector has a place");
        n - n % SECTORS as u32 + at as u32
    };
    let found = |place: &dyn Fn(u32) -> u32| {
        let root = block_sectors(prodos::ROOT).map(|n| sector(place(n))).concat();
        prodos::is_root(&root) || dos33::has_catalog(|n| sector(place(n)))
    };
    !found(&|n| n) && found(&moved)
}

/// An empty volume.
#[derive(Clone, Debug)]
pub enum Empty {
    Dos33 { volume: u8 },
    Dos32 { volume: u8 },
    ProDos { name: String },
}

impl Empty {
    /// The sectors of a 5.25 inch disk, or the blocks of any other with `total` of them, that
    /// have to be written to a disk that could have had either DOS. Their numbers are in
    /// order.
    pub fn sectors(&self, floppy: bool, total: u16, date: DateStamp) -> Vec<(u64, Vec<u8>)> {
        let mut sectors: BTreeMap<u64, Vec<u8>> = BTreeMap::new();
        if floppy {
            // Where the other DOS has its map or its directory.
            sectors.insert(dos33::vtoc(SECTORS as u8) as u64, vec![0; SECTOR_SIZE]);
            sectors.extend(block_sectors(prodos::ROOT).map(|n| (n as u64, vec![0; SECTOR_SIZE])));
        }
        match self {
            Self::Dos33 { volume } => {
                sectors.extend(dos33::empty(*volume, SECTORS as u8).into_iter().map(|(n, b)| (n as u64, b)));
            }
            Self::Dos32 { volume } => return dos33::empty(*volume, 13).into_iter().map(|(n, b)| (n as u64, b)).collect(),
            Self::ProDos { name } => {
                for (n, block) in prodos::empty(name, total, date) {
                    if floppy {
                        let halves = block.chunks(SECTOR_SIZE).map(<[u8]>::to_vec);
                        sectors.extend(block_sectors(n).map(u64::from).into_iter().zip(halves));
                    } else {
                        sectors.insert(n as u64, block);
                    }
                }
            }
        }
        sectors.into_iter().collect()
    }

    pub fn dos(&self) -> Dos {
        match self {
            Self::Dos33 { .. } => Dos::Dos33,
            Self::Dos32 { .. } => Dos::Dos32,
            Self::ProDos { .. } => Dos::ProDos,
        }
    }
}

/// The two sectors of a ProDOS block on a 5.25 inch disk.
fn block_sectors(block: u32) -> [u32; 2] {
    const BLOCKS: u32 = SECTORS as u32 / 2;
    let sector = |half: u32| block / BLOCKS * SECTORS as u32 + PRODOS_ORDER[((block % BLOCKS) * 2 + half) as usize] as u32;
    [sector(0), sector(1)]
}

/// The sectors or blocks of a disk, by number.
struct Store {
    dev: Device,
    /// Whether its blocks are each two sectors of a 5.25 inch disk.
    paired: bool,
}

impl Store {
    fn read(&self, n: u32) -> io::Result<Vec<u8>> {
        if !self.paired {
            return self.dev.read(n, 1);
        }
        let [a, b] = block_sectors(n);
        Ok([self.dev.read(a, 1)?, self.dev.read(b, 1)?].concat())
    }

    /// `Device::compare`
    fn compare(&self, n: u32) {
        self.dev.compare(if self.paired { block_sectors(n)[0] } else { n });
    }

    /// Reads `count` blocks that follow each other.
    fn read_run(&self, first: u32, count: usize) -> io::Result<Vec<u8>> {
        if !self.paired {
            return self.dev.read(first, count);
        }
        let blocks: Vec<_> = (first..first + count as u32).map(|n| self.read(n)).collect::<io::Result<_>>()?;
        Ok(blocks.concat())
    }

    /// Writes each of `changed`, those on the same track together. The Disk Manager ROM writes
    /// an entire track of a floppy disk at once.
    fn write(&self, changed: &BTreeMap<u32, Vec<u8>>) -> io::Result<()> {
        if !self.paired {
            return self.dev.write_blocks(changed);
        }
        let mut sectors = BTreeMap::new();
        for (&n, data) in changed {
            sectors.extend(block_sectors(n).into_iter().zip(data.chunks(SECTOR_SIZE).map(<[u8]>::to_vec)));
        }
        self.dev.write_blocks(&sectors)
    }

    fn write_one(&self, n: u32, data: Vec<u8>) -> io::Result<()> {
        self.write(&BTreeMap::from([(n, data)]))
    }
}

/// Operations that only an Apple II's filesystems have.
pub trait Catalog {
    fn dos(&self) -> Dos;

    /// The lines the disk's own CATALOG displays for a directory, with only the file `only`
    /// if there is one.
    fn catalog(&mut self, dir: &[&str], only: Option<&str>) -> io::Result<Vec<String>>;
}

impl Attributes {
    pub fn directory() -> Self {
        Self { file_type: DIRECTORY, aux: 0, locked: false, blocks: 0, created: None, modified: None }
    }
}

/// ProDOS's own names for the types of file that have one in BASIC's CATALOG.
const TYPE_NAMES: [(u8, &str); 15] = [
    (TEXT, "TXT"),
    (BINARY, "BIN"),
    (DIRECTORY, "DIR"),
    (0x19, "ADB"),
    (0x1A, "AWP"),
    (0x1B, "ASP"),
    (0xEF, "PAS"),
    (0xF0, "CMD"),
    (INTEGER_BASIC, "INT"),
    (0xFB, "IVR"),
    (APPLESOFT, "BAS"),
    (0xFD, "VAR"),
    (0xFE, "REL"),
    (SYSTEM, "SYS"),
    (0xB3, "S16"),
];

/// The name of a type, or its value, for example `$F1`.
pub fn type_name(file_type: u8) -> String {
    match TYPE_NAMES.iter().find(|t| t.0 == file_type) {
        Some((_, name)) => name.to_string(),
        None => format!("${file_type:02X}"),
    }
}

/// The type with a name, in either case.
pub fn type_named(name: &str) -> Option<u8> {
    TYPE_NAMES.iter().find(|t| t.1.eq_ignore_ascii_case(name)).map(|t| t.0)
}

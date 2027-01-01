//! CBM DOS, the filesystem of a Commodore drive's disks. This file has a disk's
//! name, ID, DOS version and empty directory. `files` has the files.
//!
//! The parts are in different places on each kind of disk, so each kind has a
//! `Format`.

pub mod convert;
mod dos;
#[cfg(test)]
pub use dos::after_star_help;
pub mod files;
pub mod listing;
pub mod names;
pub mod pc;
pub mod pc64;
pub mod volume;

pub use dos::DOS;

use std::io;

use crate::fs;
use crate::fs::{Change, DateStamp, FileAttributes, Unusable};
use crate::layout::commodore::{self, HEAD_SECTORS, SIDE};
use crate::layout::{Layout, Steps, Track};

fn err(kind: io::ErrorKind, msg: impl Into<String>) -> io::Error {
    io::Error::new(kind, msg.into())
}

/// The types of file, by their value in a directory entry.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum FileType {
    Del = 0,
    Seq,
    Prg,
    Usr,
    /// Records of one length, with an index.
    Rel,
    /// A run of a 1581's sectors. One with its own directory is a directory.
    Partition,
}

impl FileType {
    fn of(value: u8) -> Self {
        match value & 7 {
            1 => Self::Seq,
            2 => Self::Prg,
            3 => Self::Usr,
            4 => Self::Rel,
            5 => Self::Partition,
            _ => Self::Del,
        }
    }
}

/// A file's attributes in its directory entry.
#[derive(Clone, Debug, PartialEq)]
pub struct Attributes {
    pub file_type: FileType,
    /// DOS doesn't delete the file.
    pub locked: bool,
    /// The program that wrote the file closed it. The directory doesn't have
    /// the size of one that wasn't closed, and its last sector has no end.
    pub closed: bool,
    /// The file's sectors, with a REL file's index and all of a GEOS file's
    /// parts. A new file's are counted as it is written.
    pub blocks: u16,
    /// Bytes in a REL file's record. 0 for other types.
    pub record_length: u8,
    pub geos: Option<Geos>,
}

/// The part of a file's directory entry that only GEOS uses.
#[derive(Clone, Debug, PartialEq)]
pub struct Geos {
    /// Year, month, day, hour and minute.
    date: [u8; 5],
}

impl Geos {
    /// None when it isn't a date.
    pub fn date(&self) -> Option<DateStamp> {
        let [year, month, day, hour, minute] = self.date.map(u32::from);
        // GEOS is from 1986. A program that writes 2 digits means this century.
        let year = if year < 80 { 2000 + year } else { 1900 + year };
        chrono::NaiveDate::from_ymd_opt(year as i32, month, day)?.and_hms_opt(hour, minute, 0).map(DateStamp::from_local)
    }
}

impl Attributes {
    /// Those of a new file.
    pub fn new(file_type: FileType) -> Self {
        Self { file_type, locked: false, closed: true, blocks: 0, record_length: 0, geos: None }
    }

    /// Those of a new directory on a 1581's disk.
    pub fn directory(blocks: u16) -> Self {
        Self { blocks, ..Self::new(FileType::Partition) }
    }

    /// Those for a copy of a file with `attributes`. A file from another system
    /// is a PRG.
    fn of(attributes: &fs::Attributes) -> Self {
        match attributes {
            fs::Attributes::Cbm(a) => a.clone(),
            _ => Self::new(FileType::Prg),
        }
    }
}

impl FileAttributes for Attributes {
    /// Only a GEOS file has one.
    fn date(&self) -> Option<DateStamp> {
        self.geos.as_ref().and_then(|g| g.date())
    }

    fn protection(&self, _: Change) -> Option<&'static str> {
        self.locked.then_some("locked")
    }

    fn not_copied(&self) -> Option<Unusable> {
        match self.file_type {
            FileType::Partition => {
                Some(Unusable { skipped: files::NOT_A_FILE, error: files::NOT_A_FILE, in_image: true })
            }
            FileType::Del => Some(Unusable { skipped: "a DEL file", error: "is a DEL file", in_image: false }),
            _ => self.not_deleted(),
        }
    }

    /// The program that wrote it didn't close it.
    fn not_deleted(&self) -> Option<Unusable> {
        (!self.closed).then_some(Unusable {
            skipped: "an unclosed file",
            error: "is an unclosed file. Use validate to delete it",
            in_image: false,
        })
    }
}

/// One kind of CBM DOS disk: its tracks and sectors, and its filesystem.
#[derive(Debug, PartialEq)]
pub struct Format {
    /// Its layout's kind.
    pub(crate) layout: &'static str,
    /// The first and last track.
    pub(crate) tracks: (u16, u16),
    /// The last track of each zone of a side, and the sectors on each of its tracks. The
    /// second side's tracks are numbered after the first's.
    pub(crate) zones: &'static [(u16, u32)],
    /// The order a drive's requests are in. None for an IEEE-488 drive.
    pub(crate) io_steps: Option<Steps>,
    /// Whether it's a disk of a serial drive.
    serial: bool,
    /// Whether it can have directories.
    directories: bool,
    /// Whether DOS compares what follows a `*` in a pattern.
    pub(crate) after_star: bool,
    /// The track of the header and the directory, and the first sector of each.
    track: u16,
    header: u8,
    directory: u8,
    /// The header's first two bytes on a disk the drive formatted: the sector the
    /// directory starts at, or on an 8050's the map.
    link: [u8; 2],
    /// The DOS version, in the header's third byte. A drive writes only to
    /// disks with its own.
    pub version: u8,
    /// The header's fourth byte on a two-sided disk.
    two_sided: bool,
    /// Whether formatting leaves the free sectors unwritten.
    pub unwritten: bool,
    /// Offsets in the header.
    name: usize,
    id: usize,
    /// The DOS version and format as a directory displays them.
    dos: [u8; 2],
    map: MapKind,
    /// The first track that files can use.
    first: u16,
    /// The sectors between those of a file, and those of a directory.
    steps: (u16, u16),
    /// The groups of side sectors that a REL file can have. One that can have more
    /// than 1 has a super side sector. 0 for a DOS without REL files.
    groups: usize,
    /// The types a directory displays.
    types: &'static listing::Types,
}

/// Where a disk has the map of its free sectors.
#[derive(Clone, Copy, Debug, PartialEq)]
enum MapKind {
    /// In the header. A 1571's has the rest in its second side's directory track.
    Header,
    /// In sectors 1 and 2 of the directory's track.
    D1581,
    /// In these sectors of track 38.
    D8050(&'static [u8]),
    /// In a chain of sectors on other tracks.
    HardDisk,
}

/// Offset of the DOS version in a header.
const VERSION: usize = 2;
/// Offset of the byte that is TWO_SIDED on a 1571's two-sided disk.
const SIDES: usize = 3;
const TWO_SIDED: u8 = 0x80;

/// The most characters in a disk's name.
pub const MAX_NAME: usize = 16;

/// Fills the end of a name.
const PAD: u8 = 0xA0;

pub static FORMATS: &[Format] = &[
    Format {
        layout: "1541",
        tracks: (1, commodore::SIDE),
        zones: &commodore::ZONES,
        io_steps: Some(commodore::STEPS),
        serial: true,
        directories: false,
        after_star: false,
        unwritten: false,
        track: 18,
        header: 0,
        directory: 1,
        link: [18, 1],
        version: b'A',
        two_sided: false,
        name: 0x90,
        id: 0xA2,
        dos: *b"2A",
        map: MapKind::Header,
        first: 1,
        steps: (10, 3),
        groups: 1,
        types: &listing::TYPES_1541,
    },
    Format {
        layout: "1571",
        tracks: (1, 2 * commodore::SIDE),
        zones: &commodore::ZONES,
        io_steps: Some(commodore::STEPS),
        serial: true,
        directories: false,
        after_star: false,
        unwritten: false,
        track: 18,
        header: 0,
        directory: 1,
        link: [18, 1],
        version: b'A',
        two_sided: true,
        name: 0x90,
        id: 0xA2,
        dos: *b"2A",
        map: MapKind::Header,
        first: 1,
        steps: (6, 3),
        groups: 1,
        types: &listing::TYPES_1541,
    },
    Format {
        layout: "1581",
        tracks: (1, 80),
        zones: &[(80, 40)],
        io_steps: Some(commodore::IN_ORDER),
        serial: true,
        directories: true,
        after_star: true,
        unwritten: false,
        track: 40,
        header: 0,
        directory: 3,
        link: [40, 3],
        version: b'D',
        two_sided: false,
        name: 0x04,
        id: 0x16,
        dos: *b"3D",
        map: MapKind::D1581,
        first: 1,
        steps: (1, 1),
        groups: SUPER_GROUPS,
        types: &listing::TYPES_1581,
    },
    // DOS 1 doesn't write a version in the header.
    Format {
        layout: "2040",
        tracks: (1, commodore::SIDE),
        zones: &commodore::ZONES_DOS_1,
        io_steps: None,
        serial: false,
        directories: false,
        after_star: false,
        unwritten: true,
        track: 18,
        header: 0,
        directory: 1,
        link: [18, 1],
        version: 1,
        two_sided: false,
        name: 0x90,
        id: 0xA2,
        dos: *b"  ",
        map: MapKind::Header,
        first: 1,
        steps: (10, 3),
        groups: 0,
        types: &listing::TYPES_8050,
    },
    Format {
        layout: "8050",
        tracks: (1, commodore::SIDE_8050),
        map: MapKind::D8050(&[0, 3]),
        groups: 1,
        ..D8250
    },
    D8250,
    Format {
        layout: "D9060",
        zones: &[(commodore::HARD_DISK_TRACKS, 4 * HEAD_SECTORS as u32)],
        ..D9090
    },
    D9090,
];

const D8250: Format = Format {
    layout: "8250",
    tracks: (1, 2 * commodore::SIDE_8050),
    zones: &commodore::ZONES_8050,
    io_steps: None,
    serial: false,
    directories: false,
    after_star: false,
    unwritten: false,
    track: 39,
    header: 0,
    directory: 1,
    link: [38, 0],
    version: b'C',
    two_sided: false,
    name: 0x06,
    id: 0x18,
    dos: *b"2C",
    map: MapKind::D8050(&[0, 3, 6, 9]),
    first: 1,
    steps: (5, 3),
    groups: SUPER_GROUPS,
    types: &listing::TYPES_8050,
};

const D9090: Format = Format {
    layout: "D9090",
    tracks: (0, commodore::HARD_DISK_TRACKS - 1),
    zones: &[(commodore::HARD_DISK_TRACKS, 6 * HEAD_SECTORS as u32)],
    io_steps: None,
    serial: false,
    directories: false,
    after_star: false,
    unwritten: false,
    track: 76,
    header: 20,
    directory: 10,
    link: [76, 10],
    version: 0,
    two_sided: false,
    name: 0x06,
    id: 0x18,
    dos: *b"3A",
    map: MapKind::HardDisk,
    // Track 0 has the drive's own data.
    first: 1,
    steps: (10, 3),
    groups: SUPER_GROUPS,
    types: &listing::TYPES_8050,
};

/// The groups of side sectors a super side sector has room for.
const SUPER_GROUPS: usize = 126;

/// The filesystems of the disks in serial drives.
pub fn serial() -> impl Iterator<Item = &'static Format> {
    FORMATS.iter().filter(|f| f.serial)
}

/// The kind of disk that can have directories.
pub fn with_directories() -> &'static str {
    FORMATS.iter().find(|f| f.directories).expect("there is one").layout
}

/// The kind of disk whose DOS compares what follows a `*`.
pub fn comparing_after_star() -> &'static str {
    FORMATS.iter().find(|f| f.after_star).expect("there is one").layout
}

/// Whether a disk has two sides, in a drive that also has a mode for one of them.
pub fn is_two_sided(layout: &Layout) -> bool {
    for_layout(layout).is_some_and(|f| f.two_sided)
}

/// The filesystem a drive writes when it formats a disk with `layout`. None for
/// a disk that isn't Commodore's.
pub fn for_layout(layout: &Layout) -> Option<&'static Format> {
    FORMATS.iter().find(|f| f.layout == layout.kind)
}

/// CBM DOS with the version and format a disk has in its header.
pub fn describe(dos: &str) -> String {
    // A 2040 writes none.
    let dos = if dos.trim().is_empty() { "1" } else { dos };
    format!("CBM DOS ({dos})")
}

fn text(bytes: &[u8]) -> String {
    names::display(&names::text(bytes))
}

impl Format {
    /// The first track that files can use. Those before it have the drive's own data,
    /// for example a hard disk's list of bad sectors.
    pub fn first_track(&self) -> u16 {
        self.first
    }

    pub fn has_directories(&self) -> bool {
        self.directories
    }

    /// The filesystem as messages display it, for a disk that is about to be
    /// formatted.
    pub fn describe(&self) -> String {
        describe(&text(&self.dos))
    }

    pub fn is_hard_disk(&self) -> bool {
        self.map == MapKind::HardDisk
    }

    /// The track and sector of a hard disk's header, from its first sector. A disk that
    /// hasn't been formatted has the usual one.
    pub fn header_in(&self, first: &[u8]) -> (u16, u16) {
        self.place_in(first, PLACES.start + 2, self.header)
    }

    /// The same of its directory's start.
    pub fn directory_in(&self, first: &[u8]) -> (u16, u16) {
        self.place_in(first, PLACES.start, self.directory)
    }

    fn place_in(&self, first: &[u8], at: usize, usual: u8) -> (u16, u16) {
        match first.get(at..at + 2) {
            Some(&[track, sector]) if track as u16 == self.track => (self.track, sector as u16),
            _ => (self.track, usual as u16),
        }
    }

    /// The track and sector of the header.
    pub fn header_address(&self) -> (u16, u16) {
        (self.track, self.header as u16)
    }

    /// The sector of the image with the header.
    pub fn header(&self, layout: &Layout) -> Option<u64> {
        layout.track(self.track).map(|t| t.first + self.header as u64)
    }

    /// The heads whose sectors are parts of one track, each with its own map.
    fn heads(&self, layout: &Layout) -> u16 {
        match self.map {
            MapKind::HardDisk => layout.track(self.track).map_or(0, |t| t.sectors as u16) / HEAD_SECTORS,
            _ => 1,
        }
    }

    /// Whether `header` has this format's DOS version, for a disk whose layout is
    /// known.
    pub fn matches(&self, header: &[u8]) -> bool {
        header.get(VERSION) == Some(&self.version)
    }

    /// Whether `header` is this format's with nothing else known about the
    /// disk. Random data matches the version alone 1 time in 256.
    pub fn recognises(&self, header: &[u8]) -> bool {
        self.matches(header)
            && header.starts_with(&self.link)
            && (header.get(SIDES) == Some(&TWO_SIDED)) == self.two_sided
    }

    pub fn layout(&self) -> Option<Layout> {
        commodore::by_kind(self.layout)
    }

    /// The disk's name in its header, as a C64 displays it.
    pub fn name(&self, header: &[u8]) -> Option<String> {
        let name = header.get(self.name..self.name + MAX_NAME)?;
        let end = name.iter().rposition(|&b| b != PAD).map_or(0, |n| n + 1);
        Some(text(&name[..end]))
    }

    /// The disk's ID in its header. A character that can't be sent in a format
    /// command is `0`.
    pub fn id(&self, header: &[u8]) -> Option<[u8; 2]> {
        let id = header.get(self.id..self.id + 2)?;
        let usable = |b: u8| if b.is_ascii_uppercase() || b.is_ascii_digit() { b } else { b'0' };
        Some([usable(id[0]), usable(id[1])])
    }

    /// A header of `size` bytes with only what a drive requires before it writes
    /// a new directory.
    pub fn blank_header(&self, size: usize) -> Vec<u8> {
        let mut h = vec![0; size];
        h[..2].copy_from_slice(&self.link);
        h[VERSION] = self.version;
        if self.two_sided {
            h[SIDES] = TWO_SIDED;
        }
        h
    }

    /// The sectors of an empty directory, as a drive writes them, each with its
    /// place in the image.
    pub fn empty(&self, layout: &Layout, name: &[u8], id: [u8; 2]) -> Vec<(u64, Vec<u8>)> {
        self.empty_area(layout, &self.whole(), name, id)
    }

    /// The area of an entire disk. The map doesn't have the last tracks of a
    /// 40-track D64.
    fn whole(&self) -> Area {
        let layout = self.layout().expect("each format has a layout");
        let last = layout.tracks().last().expect("a layout has tracks").number;
        Area { track: self.track, first: self.first, last }
    }

    /// The sectors of an empty directory of a disk or of part of a 1581's.
    fn empty_area(&self, layout: &Layout, area: &Area, name: &[u8], id: [u8; 2]) -> Vec<(u64, Vec<u8>)> {
        let size = layout.sector_size().expect("a Commodore disk's sectors are one size");
        let at = |track: u16, sector: u64| layout.track(track).expect("the layout has the directory track").first + sector;
        let mut header = self.blank_header(size);
        if self.map == MapKind::D1581 {
            header[0] = area.track as u8;
        }
        header[self.name..self.id + 9].fill(PAD);
        if self.version == b'D' {
            header[self.id + 7..self.id + 9].fill(0);
        }
        header[self.name..self.name + name.len()].copy_from_slice(name);
        header[self.id..self.id + 2].copy_from_slice(&id);
        // DOS 1 has 2 spaces in the place of a version.
        let dos = if self.version == 1 { self.id + 2 } else { self.id + 3 };
        header[dos..dos + 2].copy_from_slice(&self.dos);
        let mut directory = vec![0; size];
        directory[1] = 0xFF;
        let start = at(area.track, self.directory as u64);
        let mut sectors = vec![(start, directory)];
        match self.map {
            MapKind::Header => sectors.extend(self.maps_1541(layout, area, &mut header, size)),
            MapKind::D1581 => sectors.extend(self.maps_1581(layout, area, id, size)),
            MapKind::D8050(places) => sectors.extend(self.maps_8050(layout, places, size)),
            MapKind::HardDisk => sectors.extend(self.maps_hard_disk(layout, id, size)),
        }
        sectors.push((at(area.track, self.header as u64), header));
        sectors.sort();
        sectors
    }

    /// Adds the map of free sectors of a 1541's or 1571's disk to its header.
    /// Returns the sector with the second side's.
    fn maps_1541(&self, layout: &Layout, area: &Area, header: &mut [u8], size: usize) -> Option<(u64, Vec<u8>)> {
        let mut second = vec![0; size];
        for t in layout.tracks().iter().filter(|t| area.contains(t.number)) {
            let i = ((t.number - 1) % SIDE) as usize;
            // The directory's track on the second side is all used.
            let used = match t.number {
                n if n == self.track => 2,
                n if n == self.track + SIDE => t.sectors,
                _ => 0,
            };
            let map = free(t.sectors, used).to_le_bytes();
            let count = (t.sectors - used) as u8;
            if t.number <= SIDE {
                header[MAP_1541 + i * 4] = count;
                header[MAP_1541 + i * 4 + 1..][..3].copy_from_slice(&map[..3]);
            } else {
                header[COUNTS_1571 + i] = count;
                second[i * 3..][..3].copy_from_slice(&map[..3]);
            }
        }
        layout.track(self.track + SIDE).map(|t| (t.first, second))
    }

    /// The two sectors with the map of free sectors of a 1581's disk. Only the
    /// tracks of `area` have any.
    fn maps_1581(&self, layout: &Layout, area: &Area, id: [u8; 2], size: usize) -> Vec<(u64, Vec<u8>)> {
        /// The disk is verified as it is written, and checked for errors.
        const IO: u8 = 0xC0;
        let first = layout.track(area.track).expect("the layout has the directory track").first;
        [1u8, 2].map(|n| {
            let mut s = vec![0; size];
            let next = if n == 1 { [area.track as u8, 2] } else { [0, 0xFF] };
            s[..2].copy_from_slice(&next);
            s[2..8].copy_from_slice(&[self.version, !self.version, id[0], id[1], IO, 0]);
            let mapped = |t: &&Track| (t.number - 1) / MAP_1581_TRACKS == n as u16 - 1 && area.contains(t.number);
            for t in layout.tracks().iter().filter(mapped) {
                let used = if t.number == area.track { 4 } else { 0 };
                let e = MAP_1581 + ((t.number - 1) % MAP_1581_TRACKS) as usize * 6;
                s[e] = (t.sectors - used) as u8;
                s[e + 1..][..5].copy_from_slice(&free(t.sectors, used).to_le_bytes()[..5]);
            }
            (first + n as u64, s)
        })
        .into()
    }

    /// The sectors with the map of an 8050's or 8250's disk. Each has the place of
    /// the next, and the last that of the directory.
    fn maps_8050(&self, layout: &Layout, places: &[u8], size: usize) -> Vec<(u64, Vec<u8>)> {
        let track = layout.track(MAP_8050_TRACK).expect("the layout has the map's track");
        let sector = |i: usize| {
            let mut s = vec![0; size];
            let next = places.get(i + 1).map_or([self.track as u8, self.directory], |&n| [MAP_8050_TRACK as u8, n]);
            s[..2].copy_from_slice(&next);
            s[2] = self.version;
            let first = 1 + i as u16 * MAP_8050_TRACKS;
            let end = layout.tracks().len() as u16 + 1;
            s[4] = first as u8;
            s[5] = (first + MAP_8050_TRACKS).min(end) as u8;
            for t in (first..end).take(MAP_8050_TRACKS as usize) {
                let sectors = layout.track(t).expect("a track of the layout").sectors;
                let mut bits = free(sectors, 0);
                match t {
                    MAP_8050_TRACK => places.iter().for_each(|&p| bits &= !(1 << p)),
                    // The header and the directory's first sector.
                    t if t == self.track => bits = free(sectors, 2),
                    _ => {}
                }
                put_map(&mut s[MAP_8050 + (t - first) as usize * 5..], bits);
            }
            (track.first + places[i] as u64, s)
        };
        (0..places.len()).map(sector).collect()
    }

    /// A hard disk's first sector, which has the places of the others, the one for its
    /// bad blocks, and the sectors with its map. Each of those is on the second track
    /// it is for, if it is for more than one, and has the places of the next and the
    /// one before.
    fn maps_hard_disk(&self, layout: &Layout, id: [u8; 2], size: usize) -> Vec<(u64, Vec<u8>)> {
        let mut own = vec![0; size];
        own[..CONFIGURATION.len()].copy_from_slice(&CONFIGURATION);
        own[CONFIGURATION.len()..][..2].copy_from_slice(&id);
        let heads = self.heads(layout);
        let tracks = HEAD_MAPS / heads;
        let end = layout.tracks().len() as u16;
        let place = |first: u16| [(first + 1).min(end - 1) as u8, 0];
        let mut sectors = vec![(0, own), (1, vec![0xFF; size])];
        for first in (0..end).step_by(tracks as usize) {
            let mut s = vec![0; size];
            let next = first + tracks;
            s[..2].copy_from_slice(&if next < end { place(next) } else { [0xFF; 2] });
            s[2..4].copy_from_slice(&if first > 0 { place(first - tracks) } else { [0xFF; 2] });
            s[4] = first as u8;
            s[5] = next.min(end) as u8;
            for t in first..next.min(end) {
                for head in 0..heads {
                    let bits = match (t, head) {
                        (0, 0) => free(HEAD_SECTORS as u32, 2),
                        (t, 0) if t == place(first)[0] as u16 => free(HEAD_SECTORS as u32, 1),
                        (t, 0) if t == self.track => {
                            free(HEAD_SECTORS as u32, 0) & !(1 << self.directory) & !(1 << self.header)
                        }
                        _ => free(HEAD_SECTORS as u32, 0),
                    };
                    put_map(&mut s[MAP_HARD_DISK + ((t - first) * heads + head) as usize * 5..], bits);
                }
            }
            let at = layout.track(place(first)[0] as u16).expect("a track of the layout").first;
            sectors.push((at, s));
        }
        sectors
    }
}

/// Puts a track's or head's count of free sectors and its 4 bytes of bits.
fn put_map(to: &mut [u8], bits: u64) {
    to[0] = bits.count_ones() as u8;
    to[1..5].copy_from_slice(&bits.to_le_bytes()[..4]);
}

/// The tracks files can use, and the one of them with their directory.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Area {
    track: u16,
    first: u16,
    last: u16,
}

impl Area {
    fn contains(&self, track: u16) -> bool {
        (self.first..=self.last).contains(&track)
    }
}

/// Offset in a 1541's header of the map: for each track the count of its free
/// sectors, and 3 bytes with a bit set for each one that is free.
const MAP_1541: usize = 4;
/// Offset in a 1571's header of the counts of the second side. Its bits are in
/// sector 0 of the second side's directory track.
const COUNTS_1571: usize = 0xDD;
/// Offset in a 1581's map sectors of the map: for each track a count, and 5
/// bytes of bits.
const MAP_1581: usize = 0x10;
/// The tracks in each of a 1581's two map sectors.
const MAP_1581_TRACKS: u16 = 40;
/// The track of an 8050's map sectors, and the tracks in each.
const MAP_8050_TRACK: u16 = 38;
const MAP_8050_TRACKS: u16 = 50;
/// Offset in an 8050's map sectors of the map: for each track a count, and 4 bytes
/// of bits.
const MAP_8050: usize = 6;
/// The same for a hard disk, where it is for each head on each track.
const MAP_HARD_DISK: usize = 16;
/// The heads in each of a hard disk's map sectors, those of a track following each
/// other.
const HEAD_MAPS: u16 = 48;
/// The start of a hard disk's first sector: the places of its directory, header and
/// map are its last 6 bytes. The disk's ID follows.
const CONFIGURATION: [u8; 10] = [0, 1, 0, 0xFF, 76, 10, 76, 20, 1, 0];
/// Offset of the place of the map in it.
const MAP_PLACE: usize = 8;
/// The places of the directory, the header and the map, one after the other.
const PLACES: std::ops::Range<usize> = 4..10;

/// A bit for each of `sectors`, set but for the first `used`.
fn free(sectors: u32, used: u32) -> u64 {
    ((1u64 << sectors) - 1) & !((1u64 << used) - 1)
}

/// The characters a drive's DOS uses in commands. It returns a syntax error for
/// them in a name.
const RESERVED: [char; 4] = [',', '*', '?', '='];

/// Checks an option's text and converts it to the drive's upper case.
fn command_text(option: &str, text: &str) -> Result<Vec<u8>, String> {
    if text.contains(RESERVED) {
        return Err(format!("{option}: can't contain , * ? or ="));
    }
    let upper = text.to_ascii_uppercase();
    if let Some(c) = upper.chars().find(|c| !(' '..='Z').contains(c)) {
        return Err(format!("{option}: can't contain {c}"));
    }
    Ok(upper.into_bytes())
}

/// Checks `--name` for a CBM DOS disk.
pub fn disk_name(name: &str) -> Result<Vec<u8>, String> {
    if name.chars().count() > MAX_NAME {
        return Err(format!("--name: too long, maximum {MAX_NAME} characters"));
    }
    if name.is_empty() {
        return Err("--name: can't be empty".into());
    }
    command_text("--name", name)
}

pub fn disk_id(id: &str) -> Result<[u8; 2], String> {
    if id.chars().count() != 2 {
        return Err("--id: must be 2 characters".into());
    }
    Ok(command_text("--id", id)?.try_into().expect("2 ASCII characters"))
}

#[cfg(test)]
#[path = "tests.rs"]
mod files_tests;

#[cfg(test)]
mod tests {
    use super::*;

    /// The sectors of an empty directory as the drive wrote them, read back
    /// from it in VICE after a full format with the name FULL NAME and the ID
    /// ID.
    fn written(file: &str) -> Vec<(u16, u64, Vec<u8>)> {
        let hex = |s: &str| (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect();
        file.lines()
            .map(|l| {
                let f: Vec<&str> = l.split(' ').collect();
                (f[0].parse().unwrap(), f[1].parse().unwrap(), hex(f[2]))
            })
            .collect()
    }

    fn check(layout: Layout, file: &str) {
        let f = for_layout(&layout).unwrap();
        let want: Vec<(u64, Vec<u8>)> = written(file)
            .into_iter()
            .map(|(t, s, data)| (layout.track(t).unwrap().first + s, data))
            .collect();
        let got = f.empty(&layout, b"FULL NAME", *b"ID");
        assert_eq!(got.len(), want.len(), "{}", layout.kind);
        for (g, w) in got.iter().zip(&want) {
            assert_eq!(g.0, w.0);
            let differs: Vec<_> = (0..256).filter(|&i| g.1[i] != w.1[i]).map(|i| (i, g.1[i], w.1[i])).collect();
            assert!(differs.is_empty(), "{} sector {}: {differs:x?}", layout.kind, g.0);
        }
        let header = want.iter().find(|s| Some(s.0) == f.header(&layout)).unwrap();
        assert!(f.recognises(&header.1));
        assert_eq!(FORMATS.iter().filter(|f| f.recognises(&header.1)).count(), 1);
        assert_eq!(f.name(&header.1).as_deref(), Some("FULL NAME"));
        assert_eq!(f.id(&header.1), Some(*b"ID"));
        assert!(f.recognises(&f.blank_header(256)));
    }

    #[test]
    fn empty_directories_are_the_drives_own() {
        check(commodore::d1541(), include_str!("empty-1541.txt"));
        check(commodore::d1571(), include_str!("empty-1571.txt"));
        check(commodore::d1581(), include_str!("empty-1581.txt"));
        check(commodore::d2040(), include_str!("empty-2040.txt"));
    }

    #[test]
    fn text_a_drive_cannot_be_sent() {
        let f = &FORMATS[0];
        let mut h = f.blank_header(256);
        h[f.name..f.name + 16].fill(PAD);
        h[f.name] = 0xC1;
        h[f.id..f.id + 2].copy_from_slice(b",B");
        assert_eq!(f.name(&h).as_deref(), Some("♠"));
        assert_eq!(f.id(&h), Some(*b"0B"));
    }

    #[test]
    fn disk_names() {
        assert_eq!(disk_name("New disk").unwrap(), b"NEW DISK");
        assert_eq!(disk_name("a,b").unwrap_err(), "--name: can't contain , * ? or =");
        assert_eq!(disk_name("a:b").unwrap(), b"A:B");
        assert_eq!(disk_name(&"x".repeat(17)).unwrap_err(), "--name: too long, maximum 16 characters");
        assert_eq!(disk_name("a_b").unwrap_err(), "--name: can't contain _");
        assert_eq!(disk_name("").unwrap_err(), "--name: can't be empty");
    }

    #[test]
    fn disk_ids() {
        assert_eq!(disk_id("a1").unwrap(), *b"A1");
        for id in ["", "a", "abc"] {
            assert_eq!(disk_id(id).unwrap_err(), "--id: must be 2 characters");
        }
        assert_eq!(disk_id("a,").unwrap_err(), "--id: can't contain , * ? or =");
        assert_eq!(disk_id("é1").unwrap_err(), "--id: can't contain é");
    }
}

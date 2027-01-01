//! Commodore drives and the disks in them: the parts of their DOS the
//! client uses.
//!
//! The replies are those a 1541, 1571 and 1581 returned in VICE. The disks'
//! layouts here are written separately from the client's own so a fault in one
//! isn't repeated in the other.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::os::unix::fs::FileExt;

pub const SECTOR: usize = 256;

/// Sizes of a D64, D71 and D81.
pub const D64: u64 = 174_848;
pub const D71: u64 = 349_696;
pub const D81: u64 = 819_200;
/// Of a D67, D80, D82, and a D9060's and D9090's D90.
pub const D67: u64 = 176_640;
pub const D80: u64 = 533_248;
pub const D82: u64 = 1_066_496;
pub const D90_SMALL: u64 = 5_013_504;
pub const D90: u64 = 7_520_256;

/// Empty directories as each drive wrote them, a line for each sector. VICE's c1541
/// wrote an 8250's, D9060's and D9090's.
const EMPTY_1541: &str = include_str!("../../src/fs/cbm/empty-1541.txt");
const EMPTY_1571: &str = include_str!("../../src/fs/cbm/empty-1571.txt");
const EMPTY_1581: &str = include_str!("../../src/fs/cbm/empty-1581.txt");
const EMPTY_2040: &str = include_str!("../../src/fs/cbm/empty-2040.txt");
const EMPTY_8050: &str = include_str!("../../src/fs/cbm/empty-8050.txt");
const EMPTY_8250: &str = include_str!("../../src/fs/cbm/empty-8250.txt");
const EMPTY_D9060: &str = include_str!("../../src/fs/cbm/empty-D9060.txt");
const EMPTY_D9090: &str = include_str!("../../src/fs/cbm/empty-D9090.txt");

/// Messages after a reset.
pub const D1541: &str = "73,CBM DOS V2.6 1541,00,00";
pub const D1571: &str = "73,CBM DOS V3.0 1571,00,00";
pub const D1581: &str = "73,COPYRIGHT CBM DOS V10 1581,00,00";
/// A drive that isn't Commodore's. It uses an image's own layout, and has no
/// memory commands or modes.
pub const SD2IEC: &str = "73,SD2IEC V1.0.0ATMEGA1284P-24,08,00";

/// IEEE-488 drives, whose messages after a reset don't have the drive. These are the
/// names the PET's Disk Manager ROM identifies them by.
pub const D2040: &str = "CBM DOS V1 2040";
pub const D4040: &str = "CBM DOS V2 4040";
pub const D2031: &str = "CBM DOS V2.6 2031";
pub const D8050: &str = "CBM DOS V2.7 8050";
pub const D8250: &str = "CBM DOS V2.7 8250";
pub const D9060: &str = "CBM DOS V3.0 D9060";
pub const D9090: &str = "CBM DOS V3.0 D9090";

struct Kind {
    /// The first track, and the last that DOS uses.
    first: u16,
    last: u16,
    /// The place of the header, and the offsets in it of the name and ID.
    header: Place,
    name: usize,
    id: usize,
    /// The DOS version in the header. None for a DOS that writes to any disk.
    version: Option<u8>,
    size: u64,
    empty: &'static str,
}

/// A track and a sector on it.
pub type Place = (u8, u8);

/// Another disk, for the drive while the client writes files.
pub struct Swap {
    /// How many sectors are written, or read with `reads`, before it's put in. 0 is just
    /// before the first.
    pub after: usize,
    pub reads: bool,
    pub disk: File,
    /// Whether the drive records the change. A 1541 doesn't while the Disk Manager ROM's
    /// own code runs in it.
    pub recorded: bool,
}

/// A Commodore drive and the disk in it.
pub struct Cbm {
    /// The D64, D71 or D81 file in the drive, or None for no disk.
    pub disk: Option<File>,
    pub write_protected: bool,
    /// The disk has no sectors until a full format.
    pub unformatted: bool,
    /// The error of an unformatted disk, for noise that the drive detects as a sync mark.
    /// None is error 21, for nothing on the disk.
    pub noise: Option<u8>,
    /// Sectors that fail to read.
    pub bad_read: BTreeSet<Place>,
    /// Sectors whose data a read with one try doesn't find, and how many times.
    pub weak: BTreeMap<Place, u8>,
    /// The Disk Manager ROM ignores READ's TRIES.
    pub ignores_tries: bool,
    /// Sectors that have never been written, on a disk that a 2040 formatted.
    pub no_data: BTreeSet<Place>,
    /// Tracks with nothing on them.
    pub blank_tracks: BTreeSet<u8>,
    /// Sectors that fail the check the drive makes after it writes them.
    pub bad_write: BTreeSet<Place>,
    /// A full format fails.
    pub bad_format: bool,
    /// The cylinders the Disk Manager ROM accesses without the drive's DOS, or 0.
    pub cylinders: u16,
    /// The ID in the headers of the disk's sectors. None is the one the directory's
    /// header had when DOS first read the disk.
    pub sector_id: Option<[u8; 2]>,
    /// The Disk Manager ROM formats the drive's tracks without its DOS.
    pub formats_tracks: bool,
    /// The Disk Manager ROM has READ_SET for the drive.
    pub read_set: bool,
    /// The Disk Manager ROM has WRITE_SET for the drive.
    pub write_set: bool,
    /// Tracks that can't be formatted: those with nothing on them afterwards, and
    /// those with some sectors that can be read.
    pub bad_tracks: BTreeSet<u8>,
    pub weak_tracks: BTreeSet<u8>,
    /// The disk is taken out before the FORMAT_TRACK after this many.
    pub remove_after: Option<usize>,
    /// How many more requests the drive answers before it stops until it's switched off
    /// and on. The other Commodore drives then don't answer either, because they share
    /// its bus.
    pub hangs_after: Option<usize>,
    /// Requests that have waited since it stopped.
    pub waits: usize,
    /// Tracks FORMAT_TRACK was sent for, in order.
    pub formatted: Vec<u16>,
    /// The ID of each track that FORMAT_TRACK has formatted, and the one DOS last
    /// read. None is the ID of the disk that was put in.
    pub track_ids: BTreeMap<u8, [u8; 2]>,
    pub dos_id: Option<[u8; 2]>,
    /// Its message after a reset.
    pub model: &'static str,
    /// Whether a drive that isn't Commodore's writes only to a disk with its own DOS
    /// version.
    pub checks_version: bool,
    /// Sectors read and written, in order.
    pub reads: Vec<Place>,
    pub writes: Vec<Place>,
    /// Commands received, without their data.
    pub commands: Vec<String>,
    /// Whether DOS has read the ID of the disk in the drive.
    pub known: bool,
    /// The byte in its memory that is set when the disk is changed, until it next
    /// reads one.
    pub changed: bool,
    pub swap: Option<Swap>,
    /// The Disk Manager ROM reports a changed disk until DOS next reads one.
    pub reports_changes: bool,
    /// The high byte of the number of free blocks. DOS counts them when it reads a disk.
    pub free_count: u8,
    /// The ID of the last full format. None for a disk that was formatted before
    /// it was put in.
    pub id: Option<[u8; 2]>,
    /// The DOS version it read from the disk.
    pub version: u8,
    /// A 1571's two-sided mode.
    pub two_sided_mode: bool,
    /// Whether the header it read is a two-sided disk's.
    pub two_sided_disk: bool,
    /// Drive 1, in a unit with two drives.
    pub second: Option<Box<Cbm>>,
    /// The drive's number in its unit.
    pub number: u8,
    /// A write since DOS last read the map of the disk's free sectors, which is then
    /// not the one it has in its memory.
    pub stale: bool,
}

impl Default for Cbm {
    fn default() -> Self {
        Self {
            disk: None,
            write_protected: false,
            unformatted: false,
            noise: None,
            bad_read: BTreeSet::new(),
            weak: BTreeMap::new(),
            ignores_tries: false,
            no_data: BTreeSet::new(),
            blank_tracks: BTreeSet::new(),
            bad_write: BTreeSet::new(),
            read_set: false,
            write_set: false,
            bad_format: false,
            cylinders: 0,
            sector_id: None,
            formats_tracks: false,
            bad_tracks: BTreeSet::new(),
            weak_tracks: BTreeSet::new(),
            remove_after: None,
            hangs_after: None,
            waits: 0,
            formatted: Vec::new(),
            track_ids: BTreeMap::new(),
            dos_id: None,
            model: D1541,
            checks_version: false,
            reads: Vec::new(),
            writes: Vec::new(),
            commands: Vec::new(),
            known: false,
            changed: false,
            swap: None,
            reports_changes: false,
            free_count: 0,
            id: None,
            version: 0,
            two_sided_mode: false,
            two_sided_disk: false,
            second: None,
            number: 0,
            stale: false,
        }
    }
}

/// Sectors on a track of a 5.25 inch disk.
fn sectors_on(track: u16) -> u16 {
    match (track - 1) % 35 + 1 {
        1..=17 => 21,
        18..=24 => 19,
        25..=30 => 18,
        _ => 17,
    }
}

/// The same with 77 tracks on a side.
fn sectors_on_77(track: u16) -> u16 {
    match (track - 1) % 77 + 1 {
        1..=39 => 29,
        40..=53 => 27,
        54..=64 => 25,
        _ => 23,
    }
}

impl Cbm {
    pub fn drive(&mut self, number: u8) -> Option<&mut Cbm> {
        match number {
            0 => Some(self),
            1 => self.second.as_deref_mut(),
            _ => None,
        }
    }

    /// Puts a disk in, or takes it out with None.
    pub fn insert(&mut self, disk: Option<File>) {
        self.disk = disk;
        self.known = false;
        self.id = None;
        self.sector_id = None;
        self.track_ids.clear();
        self.changed = true;
    }

    /// Does `swap` once it's due. DOS goes on with a disk that has the same ID.
    fn swap_disks(&mut self, writing: bool) {
        let done = |s: &Swap| if s.reads { self.reads.len() } else { self.writes.len() };
        if let Some(swap) = self.swap.take_if(|s| done(s) >= s.after && (writing || s.reads || s.after > 0)) {
            let was = self.known.then(|| self.read_id());
            self.insert(Some(swap.disk));
            self.dos_id = None;
            self.changed = swap.recorded;
            self.known = was == Some(self.read_id());
        }
    }

    /// Uses the drive's sector buffer. DOS closes it when the disk was changed, and the Disk
    /// Manager ROM opens it again, which has DOS read the new disk. A ROM that reports the
    /// change fails instead.
    fn use_buffer(&mut self, writing: bool) -> Result<(), String> {
        self.swap_disks(writing);
        if self.changed && self.reports_changes {
            return Err(String::new());
        }
        if self.changed && self.changed_at().is_some() {
            // The request finds the error again.
            let _ = self.initialise();
        }
        Ok(())
    }

    /// The address of the byte that is set when the disk is changed.
    fn changed_at(&self) -> Option<u16> {
        match self.model {
            D1581 => Some(0x0025),
            D1541 | D1571 | D2031 => Some(0x001C),
            D8050 | D8250 => Some(0x10A6 + self.number as u16),
            _ => None,
        }
    }

    /// The address of `free_count`.
    fn free_count_at(&self) -> Option<u16> {
        match self.model {
            D1581 => Some(0x02AA),
            D1541 | D1571 | D2031 => Some(0x02FC),
            D8050 | D8250 => Some(0x439F + self.number as u16),
            _ => None,
        }
    }

    fn size(&self) -> u64 {
        self.disk.as_ref().map_or(0, |d| d.metadata().expect("the image is open").len())
    }

    /// Whether the disk is a 1581's.
    fn is_3_5(&self) -> bool {
        self.model == D1581 || (self.model == SD2IEC && self.size() == D81)
    }

    /// The disks of this drive, or of an SD2IEC the disk in it.
    fn kind(&self) -> Kind {
        let small = Kind {
            first: 1,
            last: 35,
            header: (18, 0),
            name: 0x90,
            id: 0xA2,
            version: Some(b'A'),
            size: D64,
            empty: EMPTY_1541,
        };
        let large = Kind { last: 77, header: (39, 0), name: 6, id: 0x18, version: Some(b'C'), size: D80, empty: EMPTY_8050, ..small };
        let hard = Kind { first: 0, last: 152, header: self.hard_disk_header(), version: None, size: D90, empty: EMPTY_D9090, ..large };
        match self.model {
            D2040 => Kind { version: None, size: D67, empty: EMPTY_2040, ..small },
            D8050 => large,
            D8250 => Kind { last: 154, size: D82, empty: EMPTY_8250, ..large },
            D9060 => Kind { size: D90_SMALL, empty: EMPTY_D9060, ..hard },
            D9090 => hard,
            _ if self.is_3_5() => {
                Kind { last: 80, header: (40, 0), name: 4, id: 0x16, version: Some(b'D'), size: D81, empty: EMPTY_1581, ..small }
            }
            // A 1571 formats the sides that its mode has.
            D1571 if self.two_sided_mode => Kind {
                last: if self.two_sided_disk { 70 } else { 35 },
                size: D71,
                ..small
            },
            SD2IEC => Kind { last: if self.size() == D71 { 70 } else { 35 }, size: self.size(), ..small },
            _ => small,
        }
    }

    /// The place of a hard disk's header, which is in its first sector.
    fn hard_disk_header(&self) -> Place {
        let mut first = [0; 8];
        let read = self.disk.as_ref().map(|d| d.read_exact_at(&mut first, 0));
        match first[6..] {
            [76, sector] if matches!(read, Some(Ok(()))) => (76, sector),
            _ => (76, 20),
        }
    }

    /// Whether DOS keeps the map of a disk it has read through a reset of the
    /// computer.
    fn ieee_488(&self) -> bool {
        [D2040, D4040, D2031, D8050, D8250, D9060, D9090].contains(&self.model)
    }

    /// The header's track.
    fn directory(&self) -> u16 {
        self.kind().header.0 as u16
    }

    /// Whether DOS writes to a disk with the version it read.
    fn accepts_version(&self) -> bool {
        self.kind().version.is_none_or(|v| v == self.version)
    }

    fn sectors(&self, track: u16) -> u16 {
        match self.model {
            D1541 if track > 35 => 17,
            D2040 if (18..=24).contains(&track) => 20,
            D8050 | D8250 => sectors_on_77(track),
            D9060 => 4 * 32,
            D9090 => 6 * 32,
            _ if self.is_3_5() => 40,
            _ => sectors_on(track),
        }
    }

    fn offset(&self, (track, sector): Place) -> u64 {
        // A 4040 finds the sectors of a 2040's disk by their headers.
        let is_2040s = self.model == D4040 && self.size() == D67;
        let more = |t: u16| (is_2040s && (18..=24).contains(&t)) as u64;
        let before: u64 = (self.kind().first..track as u16).map(|t| self.sectors(t) as u64 + more(t)).sum();
        (before + sector as u64) * SECTOR as u64
    }

    /// A message of DOS. Those of DOS 2.7 and 3.0 end with the drive's number.
    fn message(&self, number: u8, text: &str, track: u16, sector: u16) -> String {
        let drive = match self.model {
            D8050 | D8250 | D9060 | D9090 => format!(",{}", self.number),
            _ => String::new(),
        };
        format!("{number:02},{text},{track:02},{sector:02}{drive}")
    }

    /// The DOS in the message after a reset, which is also error 73's.
    fn dos(&self) -> &'static str {
        self.model.split(',').nth(1).unwrap_or(self.model)
    }

    fn no_disk(&self, track: u16, sector: u16) -> String {
        match self.is_3_5() || self.model == SD2IEC {
            true => self.message(74, "DRIVE NOT READY", track, sector),
            false => self.message(21, "READ ERROR", track, sector),
        }
    }

    /// The ID that DOS last read from a sector's header.
    fn read_id(&self) -> [u8; 2] {
        self.dos_id.or(self.id).or(self.sector_id).unwrap_or_else(|| {
            let header = self.raw(self.kind().header);
            let at = self.kind().id;
            [header[at], header[at + 1]]
        })
    }

    /// Whether a track is one that only the Disk Manager ROM accesses, after those
    /// of the DOS.
    fn beyond_dos(&self, track: u16) -> bool {
        self.model == D1541 && track > 35 && track <= self.cylinders
    }

    /// The same check for a track after those of the DOS.
    fn find_beyond_dos(&self, track: u16, sector: u16) -> Result<Place, String> {
        let at = (track as u8, sector as u8);
        let end = |t: u16| self.offset((t as u8 + 1, 0));
        if self.disk.is_none() || self.blank_tracks.contains(&at.0) || self.size() < end(track) {
            return Err(self.message(21, "READ ERROR", track, sector));
        }
        if self.track_ids.get(&at.0).is_some_and(|id| *id != self.read_id()) {
            return Err(self.message(29, "DISK ID MISMATCH", track, sector));
        }
        Ok(at)
    }

    /// Checks a sector's address and that DOS can find it.
    fn find(&self, track: u16, sector: u16) -> Result<Place, String> {
        if self.beyond_dos(track) && sector < self.sectors(track) {
            return self.find_beyond_dos(track, sector);
        }
        let kind = self.kind();
        if track < kind.first || track > kind.last || sector >= self.sectors(track) {
            return Err(self.message(66, "ILLEGAL TRACK OR SECTOR", track, sector));
        }
        if self.disk.is_none() {
            return Err(self.no_disk(track, sector));
        }
        if self.unformatted || self.blank_tracks.contains(&(track as u8)) {
            let number = self.noise.filter(|_| self.unformatted).unwrap_or(21);
            return Err(self.message(number, "READ ERROR", track, sector));
        }
        if !self.known || self.track_ids.get(&(track as u8)) != self.dos_id.as_ref() {
            return Err(self.message(29, "DISK ID MISMATCH", track, sector));
        }
        Ok((track as u8, sector as u8))
    }

    fn raw(&self, at: Place) -> [u8; SECTOR] {
        let mut data = [0; SECTOR];
        let disk = self.disk.as_ref().expect("find checks for a disk");
        disk.read_exact_at(&mut data, self.offset(at)).expect("the image has every sector");
        data
    }

    /// The same with only one try.
    pub fn read_once(&mut self, track: u16, sector: u16) -> Result<[u8; SECTOR], String> {
        let at = self.find(track, sector)?;
        if let Some(left) = self.weak.get_mut(&at).filter(|n| **n > 0) {
            *left -= 1;
            self.reads.push(at);
            return Err(self.message(22, "READ ERROR", track, sector));
        }
        self.read(track, sector)
    }

    /// U1. An error is the drive's message.
    pub fn read(&mut self, track: u16, sector: u16) -> Result<[u8; SECTOR], String> {
        self.use_buffer(false)?;
        let at = self.find(track, sector)?;
        self.reads.push(at);
        if self.bad_read.contains(&at) {
            return Err(self.message(23, "READ ERROR", track, sector));
        }
        if self.no_data.contains(&at) {
            return Err(self.message(22, "READ ERROR", track, sector));
        }
        Ok(self.raw(at))
    }

    /// U2.
    pub fn write(&mut self, track: u16, sector: u16, data: &[u8]) -> Result<(), String> {
        self.use_buffer(true)?;
        let at = self.find(track, sector)?;
        if !self.accepts_version() && (self.model != SD2IEC || self.checks_version) {
            return Err(self.message(73, self.dos(), track, sector));
        }
        if self.write_protected {
            return Err(self.message(26, " WRITE PROTECT ON", track, sector));
        }
        self.writes.push(at);
        if self.bad_write.contains(&at) {
            return Err(self.message(25, "WRITE ERROR", track, sector));
        }
        self.no_data.remove(&at);
        self.put(at, data);
        self.stale = self.ieee_488();
        Ok(())
    }

    fn put(&self, at: Place, data: &[u8]) {
        let disk = self.disk.as_ref().expect("checked by the caller");
        disk.write_all_at(data, self.offset(at)).expect("the image has every sector");
    }

    /// Reads the disk's ID, DOS version and sides, as I does. The ID is in every
    /// sector's header, so it is found when the directory can't be read.
    fn initialise(&mut self) -> Result<(), String> {
        let directory = self.directory();
        self.changed = false;
        if self.disk.is_none() {
            return Err(self.no_disk(directory, 0));
        }
        self.known = !self.unformatted;
        self.free_count = 0;
        self.stale = false;
        self.dos_id = self.track_ids.get(&(directory as u8)).copied();
        self.two_sided_disk = false;
        let kind = self.kind();
        let header = self.read(directory, kind.header.1 as u16)?;
        let id_at = kind.id;
        self.sector_id.get_or_insert([header[id_at], header[id_at + 1]]);
        self.version = header[2];
        self.two_sided_disk = header[3] == 0x80 && self.size() == D71;
        Ok(())
    }

    /// Writes the empty directory a drive writes, with the name and ID.
    fn new_directory(&mut self, name: &[u8], id: [u8; 2]) {
        let Kind { header, name: name_at, id: id_at, empty, .. } = self.kind();
        let written = if self.size() == D71 { EMPTY_1571 } else { empty };
        if self.model == D2040 {
            // DOS 1 writes the other sectors of the directory's track too.
            (0..self.sectors(18) as u8).for_each(|s| self.put((18, s), &[0; SECTOR]));
        }
        for line in written.lines() {
            let mut fields = line.split(' ');
            let mut number = || fields.next().and_then(|f| f.parse::<u8>().ok()).expect("a track and a sector");
            let at = (number(), number());
            let hex = fields.next().expect("the sector's contents");
            let mut b = [0u8; SECTOR];
            for (i, b) in b.iter_mut().enumerate() {
                *b = u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16).expect("hexadecimal");
            }
            if at == header {
                b[name_at..name_at + 16].fill(0xA0);
                b[name_at..name_at + name.len()].copy_from_slice(name);
                b[id_at..id_at + 2].copy_from_slice(&id);
            } else if header.0 == 40 && at.1 < 3 {
                // Each map of a 1581's disk has the ID too.
                b[4..6].copy_from_slice(&id);
            } else if at == (0, 0) {
                // And so has a hard disk's first sector.
                b[10..12].copy_from_slice(&id);
            }
            self.put(at, &b);
        }
    }

    /// N. `text` is the name, and for a full format a comma and the ID.
    fn new_disk(&mut self, text: &[u8]) -> Result<(), String> {
        let (name, id) = match text.iter().position(|&b| b == b',') {
            Some(at) => (&text[..at], Some(&text[at + 1..])),
            None => (text, None),
        };
        if name.iter().any(|b| b"*?=".contains(b)) {
            return Err(self.message(30, "SYNTAX ERROR", 0, 0));
        }
        let name = &name[..name.len().min(16)];
        let directory = self.directory();
        let Some(id) = id else {
            self.initialise()?;
            if !self.accepts_version() {
                return Err(self.message(73, self.dos(), directory, 0));
            }
            if self.write_protected {
                return Err(self.message(26, " WRITE PROTECT ON", directory, 0));
            }
            // The ID in the header of every sector, from the last full format.
            let id = self.read_id();
            // A hard disk keeps its list of bad blocks.
            let list = matches!(self.model, D9060 | D9090).then(|| self.raw((0, 1)));
            self.new_directory(name, id);
            if let Some(list) = list {
                self.put((0, 1), &list);
            }
            return Ok(());
        };
        if self.disk.is_none() {
            return Err(self.no_disk(if self.is_3_5() { 1 } else { 0 }, 0));
        }
        if self.write_protected && self.is_3_5() {
            return Err(self.message(26, " WRITE PROTECT ON", 1, 0));
        }
        if self.write_protected || self.bad_format {
            return Err(self.message(21, "READ ERROR", 0, 0));
        }
        self.unformatted = false;
        let size = self.kind().size;
        let disk = self.disk.as_ref().expect("checked above");
        disk.set_len(size).expect("the image can be written");
        disk.write_all_at(&vec![0x01; size as usize], 0).expect("the image can be written");
        self.no_data.clear();
        if self.model == D2040 {
            // DOS 1 writes data only to the directory's track.
            disk.write_all_at(&vec![0; size as usize], 0).expect("the image can be written");
            self.no_data = (1..=35).filter(|&t| t != 18).flat_map(|t| (0..self.sectors(t) as u8).map(move |s| (t as u8, s))).collect();
        }
        self.id = Some([id[0], id[1]]);
        self.track_ids.clear();
        self.blank_tracks.clear();
        self.new_directory(name, [id[0], id[1]]);
        if matches!(self.model, D9060 | D9090) {
            // DOS lists the sectors that fail when it reads the disk back.
            let mut list = vec![0xFF; 2];
            for (track, sector) in self.bad_read.union(&self.bad_write) {
                list.extend([0xFF, *track, *sector]);
            }
            list.resize(SECTOR, 0xFF);
            self.put((0, 1), &list);
        }
        self.initialise()
    }

    /// FORMAT_TRACK, which the Disk Manager ROM does without DOS. The error is None
    /// when some sectors of the track can be read, or the message DOS has.
    pub fn format_track(&mut self, track: u16, id: [u8; 2]) -> Result<(), Option<String>> {
        if self.remove_after == Some(self.formatted.len()) {
            self.insert(None);
        }
        self.formatted.push(track);
        if self.disk.is_none() {
            return Err(Some(self.no_disk(track, 0)));
        }
        let number = track as u8;
        if self.unformatted {
            self.unformatted = false;
            self.blank_tracks = (1..=self.last_track() as u8).collect();
        }
        let end = self.offset((number, 0)) + self.sectors(track) as u64 * SECTOR as u64;
        let disk = self.disk.as_ref().expect("checked above");
        if self.size() < end {
            disk.set_len(end).expect("the image can be written");
        }
        disk.write_all_at(&vec![0; self.sectors(track) as usize * SECTOR], self.offset((number, 0)))
            .expect("the image can be written");
        self.track_ids.insert(number, id);
        if self.bad_tracks.contains(&number) {
            self.blank_tracks.insert(number);
            return Err(Some(self.message(21, "READ ERROR", track, 0)));
        }
        self.blank_tracks.remove(&number);
        if self.weak_tracks.contains(&number) { Err(None) } else { Ok(()) }
    }

    /// The last track the drive's heads reach.
    pub fn last_track(&self) -> u16 {
        match self.model {
            D1571 => 70,
            D1541 => self.cylinders.max(35),
            _ => self.kind().last,
        }
    }

    /// The sectors FORMAT_TRACK writes on a track.
    pub fn sectors_to_format(&self, track: u16) -> u16 {
        self.sectors(track)
    }

    /// Executes a command and returns the reply. A command for a disk has the drive's
    /// number.
    pub fn command(&mut self, command: &[u8]) -> Vec<u8> {
        if let [b'M', b'-', b'R', 0xA7, 0x10, 1] | [b'M', b'-', _, 0xA0, 0x43, 1, ..] | [b'I', b'1'] | [b'N', b'1', b':', ..] = command {
            return match &mut self.second {
                Some(d) => d.execute(command),
                None => format!("{}\r", self.message(74, "DRIVE NOT READY", 0, 0)).into_bytes(),
            };
        }
        self.execute(command)
    }

    fn execute(&mut self, command: &[u8]) -> Vec<u8> {
        self.swap_disks(false);
        let printable = |b: &u8| if b.is_ascii_graphic() || *b == b' ' { *b as char } else { '.' };
        self.commands.push(command.iter().map(printable).collect());
        // The port with the write protect sensor, and its value for a disk that
        // isn't protected and one that is.
        let (port, open, protected) = if self.is_3_5() { (0x4001, 0xD5, 0x95) } else { (0x1C00, 0xD6, 0xC6) };
        if let [b'M', b'-', b'R', lo @ (0x12 | 0x13), 0, 1] = command
            && self.model != SD2IEC
            && self.known
        {
            return vec![self.read_id()[*lo as usize - 0x12]];
        }
        // DOS 1 has an ID for each drive.
        if let [b'M', b'-', b'R', lo @ 0x8E..=0x91, 0, 1] = command
            && self.model == D2040
        {
            let id = self.drive((lo - 0x8E) / 2).map_or([0; 2], |d| d.read_id());
            return vec![id[*lo as usize % 2]];
        }
        let version_at = if self.is_3_5() { 0x006F } else { 0x0101 };
        let unknown = || Err(self.message(30, "SYNTAX ERROR", 0, 0));
        let r = match command {
            [b'M', b'-', ..] if self.model == SD2IEC => unknown(),
            [b'M', b'-', b'R', lo, hi, 1] => {
                let at = u16::from_le_bytes([*lo, *hi]);
                return vec![match at {
                    a if a == port && self.write_protected => protected,
                    a if a == port => open,
                    a if a == version_at => self.version,
                    a if Some(a) == self.free_count_at() => self.free_count,
                    a if Some(a) == self.changed_at() => self.changed as u8,
                    _ => 0,
                }];
            }
            [b'M', b'-', b'W', lo, hi, 1, value] => {
                match u16::from_le_bytes([*lo, *hi]) {
                    a if a == version_at => self.version = *value,
                    a if Some(a) == self.free_count_at() => self.free_count = *value,
                    _ => {}
                }
                Ok(())
            }
            [b'U', b'0', b'>', b'M', mode] if self.model == D1571 => {
                self.two_sided_mode = *mode == b'1';
                // It then reads the disk, and returns that error with the mode
                // changed.
                match self.disk.is_none() || self.unformatted {
                    true => Err(self.message(21, "READ ERROR", 18, 0)),
                    false => Ok(()),
                }
            }
            [b'I', ..] => self.initialise(),
            [b'N', b'0' | b'1', b':', text @ ..] => self.new_disk(text),
            _ => unknown(),
        };
        let mut reply = r.err().unwrap_or("00, OK,00,00".into()).into_bytes();
        reply.push(b'\r');
        reply
    }
}

/// Whether a message is about one sector, so a test or a copy goes on to the
/// next.
pub fn one_sector(message: &str) -> bool {
    matches!(&message[..2], "20" | "21" | "22" | "23" | "24" | "25" | "27" | "28")
}

//! An Apple II's Disk II drives, and a drive that the code in a card's ROM controls, as
//! the Disk Manager ROM reports them.

use std::collections::BTreeSet;
use std::fs::File;
use std::os::unix::fs::FileExt;
use std::sync::{Arc, Mutex};
#[cfg(not(test))]
use std::time::Instant;

use super::*;

pub const SECTOR: usize = 256;
pub const SECTORS: u32 = 16;
/// The tracks the Disk Manager ROM accepts.
const TRACKS: u16 = 40;

/// The place on its track in a DSK file of the sector with each number in its header.
const PLACES: [u64; 16] = [0, 7, 14, 6, 13, 5, 12, 4, 11, 3, 10, 2, 9, 1, 8, 15];

#[derive(Default)]
pub struct DiskII {
    /// The DSK or D13 file in the drive, or None for no disk.
    pub disk: Option<File>,
    /// The disk has 13 sectors on a track.
    pub thirteen: bool,
    /// Sectors of a 13-sector disk that have a header and no data.
    pub no_data: BTreeSet<(u16, u16)>,
    /// Sectors of a 13-sector disk that have a 16-sector one in place of their data.
    pub other_format: BTreeSet<(u16, u16)>,
    pub write_protected: bool,
    /// The volume number in the sectors' headers.
    pub volume: u8,
    /// Tracks that aren't formatted.
    pub blank: BTreeSet<u16>,
    /// The track the head is at.
    pub head: u16,
    /// Sectors that fail to read, as the track and the number in the header.
    pub bad_read: BTreeSet<(u16, u16)>,
    /// Tracks that can't be written or formatted.
    pub bad_tracks: BTreeSet<u16>,
    /// The READs, as the track, the first sector and how many.
    pub reads: Vec<(u16, u16, u32)>,
    /// The volume number each FORMAT_TRACK had, with its track.
    pub formatted: Vec<(u16, u8)>,
}

/// S6D1 and S6D2.
pub type DiskIIs = Arc<Mutex<[Option<DiskII>; 2]>>;

/// A block drive, S7D1.
#[derive(Default)]
pub struct Block {
    pub disk: Option<File>,
    /// The disk can be taken out, for example a 3.5 inch one.
    pub removable: bool,
    /// How many requests it answers before the code in the card's ROM never returns.
    pub hangs_after: Option<usize>,
}

pub type Blocks = Arc<Mutex<Option<Block>>>;

impl DiskII {
    fn sectors(&self) -> u32 {
        if self.thirteen { 13 } else { SECTORS }
    }

    fn offset(&self, track: u16, sector: u16) -> u64 {
        let place = if self.thirteen { sector as u64 } else { PLACES[sector as usize] };
        (track as u64 * self.sectors() as u64 + place) * SECTOR as u64
    }

    /// The sectors of `r` up to the first that can't be read.
    fn read(&mut self, r: &Range) -> (Vec<u8>, Vec<u32>) {
        let mut data = vec![0; r.count as usize * SECTOR];
        let mut bad = Vec::new();
        for (n, to) in data.chunks_mut(SECTOR).enumerate() {
            let sector = r.sector + n as u16;
            let at = (r.track, sector);
            let readable = !self.blank.contains(&r.track)
                && ![&self.bad_read, &self.no_data, &self.other_format].iter().any(|s| s.contains(&at));
            let read = self.disk.as_ref().filter(|_| readable).map(|f| f.read_exact_at(to, self.offset(r.track, sector)));
            if !matches!(read, Some(Ok(()))) {
                to.fill(0);
                bad.push(n as u32);
            }
        }
        (data, bad)
    }

    /// A write is only to a track that is formatted.
    fn write(&mut self, r: &Range, data: &[u8]) -> bool {
        let Some(disk) = self.disk.as_ref().filter(|_| !self.blank.contains(&r.track) && !self.bad_tracks.contains(&r.track)) else {
            return false;
        };
        for (n, from) in data.chunks(SECTOR).enumerate() {
            let sector = r.sector + n as u16;
            disk.write_all_at(from, self.offset(r.track, sector)).expect("the image can be written");
            self.bad_read.remove(&(r.track, sector));
            self.no_data.remove(&(r.track, sector));
            self.other_format.remove(&(r.track, sector));
        }
        true
    }

    fn check(&self, r: &Range, max: u32) -> Result<(), u8> {
        if r.size != SECTOR || r.count == 0 || r.count > max {
            return Err(BAD_REQUEST);
        }
        match r.track < TRACKS && r.side == 0 && r.sector as u32 + r.count <= SECTORS {
            true => Ok(()),
            false => Err(OUT_OF_RANGE),
        }
    }

    /// Whether `r` has a sector that the disk's kind doesn't.
    fn is_past_the_track(&self, r: &Range) -> bool {
        r.sector as u32 + r.count > self.sectors()
    }

    /// The status of a sector of `r` that can't be read.
    fn status(&self, r: &Range, bad: u32) -> u8 {
        match (r.track, r.sector + bad as u16) {
            at if self.no_data.contains(&at) => NO_DATA,
            at if self.other_format.contains(&at) => OTHER_FORMAT,
            _ => TRACK_ERROR,
        }
    }

    pub fn request(&mut self, max_data: usize, message_type: u8, p: &[u8]) -> (u8, Vec<u8>) {
        let start = Instant::now();
        let failed = |done: u32| (TRACK_ERROR, failure([0; 3], done, READ_RETRIES, "", start));
        if message_type == IDENTIFY {
            let formatted = self.disk.is_some() && !self.blank.contains(&self.head);
            let mut d = identity(Identity {
                kind: FLOPPY_DRIVE,
                flags: REMOVABLE | if self.write_protected { PROTECTED } else { 0 },
                size: SECTOR,
                detects: PROTECTED,
                density: 0,
                capacity: 0,
                geometry: (0, 0, if formatted { self.sectors() as u8 } else { SECTORS as u8 }),
                text: ["Disk II", "", ""],
                drives: 0,
            });
            d.extend([if formatted { self.volume } else { 0 }, 0, 0, 0]);
            return (OK, d);
        }
        let test = matches!(message_type, WRITE_TEST_PATTERN | VERIFY_TEST_PATTERN);
        if test && p[1] != RANDOM_SECTOR {
            return (UNSUPPORTED, vec![]);
        }
        let params = if test { pattern_params(p) } else { None };
        let r = range(p);
        if test && params.is_none() || message_type == FORMAT_TRACK && !matches!((r.sector, r.count), (0, 13 | SECTORS)) {
            return (BAD_REQUEST, vec![]);
        }
        if let Err(s) = self.check(&r, max_count(message_type, max_data, SECTOR)) {
            return (s, vec![]);
        }
        if matches!(message_type, WRITE | WRITE_TEST_PATTERN | FORMAT_TRACK) && self.write_protected {
            return (WRITE_PROTECTED, vec![]);
        }
        self.head = r.track;
        if message_type != FORMAT_TRACK && self.is_past_the_track(&r) {
            return failed(0);
        }
        let want = params.map(|(seed, mask)| random_pattern(seed, mask, SECTOR).repeat(r.count as usize));
        match message_type {
            READ => {
                self.reads.push((r.track, r.sector, r.count));
                match self.read(&r) {
                    (data, bad) if bad.is_empty() => (OK, data),
                    (_, bad) => (self.status(&r, bad[0]), failed(bad[0]).1),
                }
            }
            WRITE => match self.write(&r, &p[16..16 + r.count as usize * SECTOR]) {
                true => (OK, vec![]),
                false => failed(0),
            },
            FORMAT_TRACK => {
                if self.disk.is_none() || self.bad_tracks.contains(&r.track) {
                    return failed(0);
                }
                if r.count != self.sectors() {
                    // The other tracks are still of the other kind.
                    self.thirteen = !self.thirteen;
                    self.blank = (0..TRACKS).collect();
                    self.no_data.clear();
                    self.other_format.clear();
                    let size = 35 * self.sectors() as u64 * SECTOR as u64;
                    self.disk.as_ref().expect("checked").set_len(size).expect("the image can be changed");
                }
                self.formatted.push((r.track, p[17]));
                self.volume = p[17];
                self.blank.remove(&r.track);
                self.write(&r, &vec![0; r.count as usize * SECTOR]);
                (OK, with_retries(0))
            }
            WRITE_TEST_PATTERN => match self.write(&r, &want.expect("checked")) {
                true => (OK, [with_retries(0), bitmap(r.count, &[])].concat()),
                false => failed(0),
            },
            _ => {
                let want = want.expect("checked");
                let (data, unreadable) = self.read(&r);
                let bytes = |s: u32| s as usize * SECTOR..(s as usize + 1) * SECTOR;
                let differs: Vec<u32> =
                    (0..r.count).filter(|s| !unreadable.contains(s) && data[bytes(*s)] != want[bytes(*s)]).collect();
                (OK, verify_response(r.count, 0, &unreadable, &differs))
            }
        }
    }
}

pub fn copy_track(drives: &mut [Option<DiskII>; 2], units: [usize; 2], p: &[u8]) -> (u8, Vec<u8>) {
    let start = Instant::now();
    let ranges = [range(p), range(&[&p[..8], &p[16..24]].concat())];
    for (n, r) in ranges.iter().enumerate() {
        if let Err(s) = drives[units[n]].as_ref().expect("listed").check(r, MAX_COUNT) {
            return (s, if s == BAD_REQUEST { vec![] } else { vec![n as u8, 0, 0, 0] });
        }
    }
    let from = drives[units[0]].as_mut().expect("listed");
    let (data, unreadable) = from.read(&ranges[0]);
    if from.is_past_the_track(&ranges[0]) {
        return (TRACK_ERROR, failure([0; 3], 0, READ_RETRIES, "", start));
    }
    let to = drives[units[1]].as_mut().expect("listed");
    if to.write_protected {
        return (WRITE_PROTECTED, vec![1, 0, 0, 0]);
    }
    let count = ranges[0].count;
    if !to.is_past_the_track(&ranges[1]) && to.write(&ranges[1], &data) {
        return (OK, [with_retries(0), bitmap(count, &unreadable), bitmap(count, &[])].concat());
    }
    let mut d = failure([0; 3], 0, READ_RETRIES, "", start);
    d[3] = 1;
    (TRACK_ERROR, d)
}

impl Block {
    /// The requests a hard disk on a CFFA card answers.
    pub fn request(&mut self, max_data: usize, message_type: u8, p: &[u8]) -> (u8, Vec<u8>) {
        let Some(disk) = &self.disk else { return (NO_MEDIA, vec![]) };
        if message_type != IDENTIFY {
            return ide(disk, BLOCK_DRIVE, max_data, message_type, p);
        }
        let mut d = identity(Identity {
            kind: BLOCK_DRIVE,
            flags: PRESENT | if self.removable { REMOVABLE } else { 0 },
            size: 512,
            detects: PRESENT,
            density: 0,
            capacity: sectors_of(disk),
            geometry: (0, 0, 0),
            text: ["Hard disk", "", ""],
            drives: 0,
        });
        d.extend([0; 4]);
        (OK, d)
    }
}

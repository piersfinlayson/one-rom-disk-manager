//! Disk layouts: the tracks of a disk, the sectors on each and their order in
//! an image file.
//!
//! A layout belongs to a disk, not to the machine or drive that reads it. Each
//! family of disks has its layouts in a module of its own.

pub mod amiga;
pub mod apple;
pub mod commodore;

use crate::system::Disks;
use crate::codes::{DENSITY_DD, DENSITY_HD};

/// Bytes in a sector of a hard disk and of an image of one.
pub const HARD_DISK_SECTOR: usize = 512;

/// The layout of the disk in a floppy drive the machine controls directly, from
/// the density or the sectors on a track that IDENTIFY has.
pub fn of_drive(disks: Option<Disks>, density: u8, sectors: u8) -> Option<Layout> {
    match (disks?, density, sectors) {
        (Disks::Amiga, DENSITY_DD, _) => Some(amiga::dd()),
        (Disks::Amiga, DENSITY_HD, _) => Some(amiga::hd()),
        (Disks::Apple, _, 16) => Some(apple::sixteen()),
        (Disks::Apple, _, 13) => Some(apple::thirteen()),
        _ => None,
    }
}

/// A disk's tracks, in the order of an image file.
#[derive(Clone, Debug, PartialEq)]
pub struct Layout {
    /// The disk's kind as messages display it, for example `DD`.
    pub kind: &'static str,
    tracks: Vec<Track>,
}

/// A track and its place in the image.
#[derive(Clone, Debug, PartialEq)]
pub struct Track {
    /// Its number, as the drive numbers it.
    pub number: u16,
    /// None when the drive's addresses don't include a side.
    pub side: Option<u8>,
    /// The number of its lowest sector.
    pub first_sector: u16,
    pub sectors: u32,
    pub sector_size: usize,
    /// For a drive that passes each sector on as it reads or writes it. None for
    /// one that reads or writes a run of sectors at once.
    pub steps: Option<Steps>,
    /// The number of each sector in the header on the disk, for a disk whose DOS has
    /// other numbers. The drive uses these, and reads and writes the track in one turn.
    pub headers: Option<&'static [u8]>,
    /// Sectors before it in the image.
    pub first: u64,
    /// Bytes before it in the image.
    pub offset: u64,
}

/// From the last sector of one request to the first of the next, when the Disk Manager ROM has
/// its own code in the drive and a request is for a few sectors. In MAME, on a 1541, a gap
/// under 8 costs another turn of the disk.
const RUN_GAP: u32 = 9;

/// How far apart the sectors of a set are.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Spacing {
    /// From one sector of a set to the next.
    pub step: u32,
    /// From the last sector of a set to the first of the next.
    pub gap: u32,
}

/// From one sector to the next one to request, when a request is for one
/// sector.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Steps {
    pub read: u32,
    pub write: u32,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Access {
    Read,
    Write,
}

/// Consecutive sectors on one track, counted from 0.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Run {
    pub first: u32,
    pub count: u32,
}

impl Layout {
    /// The layout of `tracks`, whose `first` and `offset` are set here.
    pub fn new(kind: &'static str, tracks: impl IntoIterator<Item = Track>) -> Self {
        let (mut first, mut offset) = (0, 0);
        let tracks = tracks
            .into_iter()
            .map(|t| {
                let t = Track { first, offset, ..t };
                first += t.sectors as u64;
                offset += t.bytes() as u64;
                t
            })
            .collect();
        Self { kind, tracks }
    }

    pub fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    pub fn sectors(&self) -> u64 {
        self.tracks.last().map_or(0, |t| t.first + t.sectors as u64)
    }

    /// Bytes on the disk, and in an image of it.
    pub fn bytes(&self) -> u64 {
        self.tracks.last().map_or(0, |t| t.offset + t.bytes() as u64)
    }

    /// Bytes in every sector. None when that differs between tracks.
    pub fn sector_size(&self) -> Option<usize> {
        let size = self.tracks.first()?.sector_size;
        self.tracks.iter().all(|t| t.sector_size == size).then_some(size)
    }

    /// Sectors on the longest track.
    pub fn longest_track(&self) -> u32 {
        self.tracks.iter().map(|t| t.sectors).max().unwrap_or(0)
    }

    /// The track with sector `n` of the image, and the sector counted from 0
    /// on the track.
    #[cfg(test)]
    pub fn find(&self, n: u64) -> Option<(&Track, u32)> {
        let i = self.tracks.partition_point(|t| t.first + t.sectors as u64 <= n);
        self.tracks.get(i).map(|t| (t, (n - t.first) as u32))
    }

    /// The tracks that `count` sectors from sector `n` of the image are on, and
    /// the sectors on each.
    pub fn spans(&self, n: u64, count: u64) -> impl Iterator<Item = (&Track, Run)> {
        let end = n + count;
        let start = self.tracks.partition_point(|t| t.first + t.sectors as u64 <= n);
        self.tracks[start..].iter().take_while(move |t| t.first < end).map(move |t| {
            let first = n.saturating_sub(t.first) as u32;
            let last = (end - t.first).min(t.sectors as u64) as u32;
            (t, Run { first, count: last - first })
        })
    }

    /// The track the drive numbers `number`, on its first side.
    pub fn track(&self, number: u16) -> Option<&Track> {
        self.tracks.iter().find(|t| t.number == number)
    }
}

impl Track {
    /// A track of `sectors` sectors numbered from 0.
    pub fn new(number: u16, side: Option<u8>, sectors: u32, sector_size: usize) -> Self {
        Self {
            number,
            side,
            first_sector: 0,
            sectors,
            sector_size,
            steps: None,
            headers: None,
            first: 0,
            offset: 0,
        }
    }

    pub fn bytes(&self) -> usize {
        self.sectors as usize * self.sector_size
    }

    /// The number the drive has for sector `n`, counted from 0 in the image.
    pub fn header(&self, n: u32) -> u16 {
        match self.headers {
            Some(h) => h[n as usize] as u16,
            None => self.first_sector + n as u16,
        }
    }

    /// The sector, counted from 0 in the image, that is number `n` in the drive's order.
    pub fn sector_with_header(&self, n: u32) -> u32 {
        let place = self.headers.and_then(|h| h.iter().position(|&x| x as u32 == n));
        place.map_or(n, |s| s as u32)
    }

    /// The track as messages display it: `6 side 1`, or `18` when the drive's
    /// addresses don't include a side.
    pub fn name(&self) -> String {
        match self.side {
            Some(side) => format!("{} side {side}", self.number),
            None => self.number.to_string(),
        }
    }

    /// Whether the Disk Manager ROM reads and writes the sectors of a request in order. It
    /// chooses the order for a drive with its own DOS, whose addresses don't have a side.
    pub fn in_order(&self) -> bool {
        self.side.is_some()
    }

    pub fn all(&self) -> Run {
        Run {
            first: 0,
            count: self.sectors,
        }
    }

    /// The requests that read or write `run`, in the order to send them. Each has at
    /// most `max` sectors. A track with steps has one request when `run` fits in it,
    /// because the Disk Manager ROM then chooses the order. When it doesn't fit, each
    /// has one sector, unless `any_order` is set for a drive that reads and writes
    /// neighbouring sectors as quickly as others. A track with headers has one for the
    /// entire track, and otherwise one for each sector.
    pub fn requests(&self, run: Run, max: u32, access: Access, any_order: bool) -> Vec<Run> {
        let stepped = self.steps.is_some() && !any_order && self.step(access) != 1;
        if (stepped && run.count > max) || (self.headers.is_some() && (run != self.all() || run.count > max)) {
            return self.singly(run, access);
        }
        let max = max.max(1);
        let end = run.first + run.count;
        (run.first..end)
            .step_by(max as usize)
            .map(|first| Run {
                first,
                count: max.min(end - first),
            })
            .collect()
    }

    /// The requests that read or write `sectors`, in the order to send them. They are counted
    /// from 0 in the image, and ascending. `max` and `any_order` are as for `requests`.
    pub fn requests_of(&self, sectors: &[u32], max: u32, access: Access, any_order: bool) -> Vec<Run> {
        let mut runs: Vec<Run> = Vec::new();
        for &s in sectors {
            match runs.last_mut() {
                Some(r) if r.first + r.count == s => r.count += 1,
                _ => runs.push(Run { first: s, count: 1 }),
            }
        }
        let stepped = self.steps.is_some() && self.step(access) != 1;
        if runs.len() > 1 && (self.headers.is_some() || (stepped && !any_order)) {
            return self.each(sectors, access);
        }
        let runs = runs.into_iter().flat_map(|r| self.requests(r, max, access, any_order));
        if stepped { self.apart(runs.collect()) } else { runs.collect() }
    }

    /// `sectors` in sets of at most `max`, in the order to send them, for a request that has
    /// sectors which aren't next to each other.
    pub fn sets_of(&self, sectors: &[u32], max: u32, spacing: Spacing) -> Vec<Vec<u32>> {
        let mut left: Vec<u32> = sectors.to_vec();
        let mut sets = Vec::new();
        let mut at = left.first().copied().unwrap_or(0);
        while !left.is_empty() {
            let mut set = Vec::new();
            while !left.is_empty() && set.len() < max.max(1) as usize {
                let next = (0..left.len()).min_by_key(|&i| (left[i] + self.sectors - at) % self.sectors).unwrap();
                set.push(left.remove(next));
                at = (set[set.len() - 1] + spacing.step) % self.sectors;
            }
            at = (set[set.len() - 1] + spacing.gap) % self.sectors;
            set.sort();
            sets.push(set);
        }
        sets
    }

    /// `runs` in an order that has each start at least RUN_GAP after the end of the one before.
    fn apart(&self, mut runs: Vec<Run>) -> Vec<Run> {
        let mut order = Vec::with_capacity(runs.len());
        let mut at = 0;
        while !runs.is_empty() {
            let next = runs.iter().position(|r| r.first >= at).unwrap_or(0);
            let run = runs.remove(next);
            at = (run.first + run.count - 1 + RUN_GAP) % self.sectors;
            order.push(run);
        }
        order
    }

    /// From one sector to the next that the drive's DOS is ready for.
    fn step(&self, access: Access) -> u32 {
        match (self.steps, access) {
            (None, _) => 1,
            (Some(s), Access::Read) => s.read,
            (Some(s), Access::Write) => s.write,
        }
    }

    /// A request for each sector of `run`, in the order to send them.
    pub fn singly(&self, run: Run, access: Access) -> Vec<Run> {
        self.each(&(run.first..run.first + run.count).collect::<Vec<_>>(), access)
    }

    /// A request for each of `sectors`, in the order to send them.
    fn each(&self, wanted: &[u32], access: Access) -> Vec<Run> {
        if self.headers.is_some() {
            // From the number of one sector to that of the next request's, which is 9 places
            // later on the disk. The sectors of a 16-sector track are in the order of their
            // numbers, and a 13-sector one's are 10 apart. 7 places is faster to read on that
            // one, but slower to write when USB adds a delay.
            let step = if self.sectors == 13 { 12 } else { 9 };
            let sectors = (0..self.sectors).map(|n| self.sector_with_header(n * step % self.sectors));
            return sectors.filter(|s| wanted.contains(s)).map(|first| Run { first, count: 1 }).collect();
        }
        let step = self.step(access);
        let mut left = vec![false; self.sectors as usize];
        wanted.iter().for_each(|&s| left[s as usize] = true);
        let mut at = wanted.first().copied().unwrap_or(0);
        (0..wanted.len())
            .map(|_| {
                while !left[at as usize] {
                    at = (at + 1) % self.sectors;
                }
                left[at as usize] = false;
                let r = Run { first: at, count: 1 };
                at = (at + step) % self.sectors;
                r
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Tracks of `sectors` sectors, each numbered from 1.
    fn from_one(t: Track) -> Track {
        Track { first_sector: 1, ..t }
    }

    /// The sector of the image at a drive's own address.
    fn at(l: &Layout, number: u16, side: Option<u8>, sector: u16) -> u64 {
        let t = l.tracks().iter().find(|t| t.number == number && t.side == side).unwrap();
        assert!(sector >= t.first_sector && ((sector - t.first_sector) as u32) < t.sectors);
        t.first + (sector - t.first_sector) as u64
    }

    /// Every sector of the image is found on its track, and the tracks follow
    /// each other without a gap.
    fn check(l: &Layout, sectors: u64, bytes: u64) {
        assert_eq!((l.sectors(), l.bytes()), (sectors, bytes), "{}", l.kind);
        let mut n = 0;
        let mut offset = 0;
        for t in l.tracks() {
            assert_eq!((t.first, t.offset), (n, offset));
            for s in 0..t.sectors {
                assert_eq!(l.find(n), Some((t, s)));
                n += 1;
            }
            offset += t.bytes() as u64;
        }
        assert_eq!(l.find(n), None);
    }

    fn zoned(kind: &'static str, tracks: std::ops::RangeInclusive<u16>, sectors: impl Fn(u16) -> u32) -> Layout {
        Layout::new(kind, tracks.map(|t| Track::new(t, None, sectors(t), 256)))
    }

    #[test]
    fn a_dos_1_disk() {
        let l = zoned("DOS 1", 1..=35, |t| match t {
            1..=17 => 21,
            18..=24 => 20,
            25..=30 => 18,
            _ => 17,
        });
        check(&l, 690, 690 * 256);
        assert_eq!(at(&l, 18, None, 19), 357 + 19);
        assert_eq!(at(&l, 19, None, 0), 377);
    }

    #[test]
    fn an_8250_disk() {
        let l = zoned("8250", 1..=154, |t| match (t - 1) % 77 + 1 {
            1..=39 => 29,
            40..=53 => 27,
            54..=64 => 25,
            _ => 23,
        });
        check(&l, 4166, 1_066_496);
        assert_eq!(at(&l, 78, None, 0), 2083);
        assert_eq!(l.track(154).unwrap().name(), "154");
    }

    #[test]
    fn a_1581_disk() {
        let l = zoned("1581", 1..=80, |_| 40);
        check(&l, 3200, 819_200);
        assert_eq!(at(&l, 40, None, 0), 1560);
    }

    #[test]
    fn an_apple_ii_disk() {
        let l = Layout::new("Apple II", (0..35).map(|t| Track::new(t, None, 16, 256)));
        check(&l, 560, 143_360);
        assert_eq!(at(&l, 17, None, 15), 17 * 16 + 15);
    }

    #[test]
    fn a_pc_1440k_disk() {
        let tracks = (0..80).flat_map(|c| [0, 1].map(|s| from_one(Track::new(c, Some(s), 18, 512))));
        let l = Layout::new("1.44MB", tracks);
        check(&l, 2880, 1_474_560);
        assert_eq!(at(&l, 0, Some(1), 1), 18);
        assert_eq!(at(&l, 79, Some(1), 18), 2879);
        assert_eq!(l.sector_size(), Some(512));
    }

    /// An 8 inch CP/M disk, whose first track is single density.
    #[test]
    fn a_disk_with_two_sector_sizes() {
        let tracks = (0..77).map(|c| from_one(Track::new(c, Some(0), 26, if c == 0 { 128 } else { 256 })));
        let l = Layout::new("8 inch", tracks);
        check(&l, 77 * 26, 26 * 128 + 76 * 26 * 256);
        assert_eq!(l.sector_size(), None);
        assert_eq!(l.track(1).unwrap().offset, 26 * 128);
    }

    #[test]
    fn spans_split_at_tracks() {
        let l = commodore::d1541();
        let spans = |n, count| l.spans(n, count).map(|(t, r)| (t.number, r.first, r.count)).collect::<Vec<_>>();
        assert_eq!(spans(0, 21), [(1, 0, 21)]);
        assert_eq!(spans(20, 2), [(1, 20, 1), (2, 0, 1)]);
        assert_eq!(spans(350, 30), [(17, 14, 7), (18, 0, 19), (19, 0, 4)]);
        assert_eq!(spans(682, 1), [(35, 16, 1)]);
    }

    #[test]
    fn requests_split_at_the_most_sectors() {
        let t = Track::new(0, Some(0), 11, 512);
        let runs = |max| t.requests(t.all(), max, Access::Read, false).iter().map(|r| (r.first, r.count)).collect::<Vec<_>>();
        assert_eq!(runs(127), [(0, 11)]);
        assert_eq!(runs(4), [(0, 4), (4, 4), (8, 3)]);
        let some = Run { first: 9, count: 2 };
        assert_eq!(t.requests(some, 127, Access::Write, false), [some]);
    }

    #[test]
    fn sets_have_every_sector_once() {
        let l = commodore::d1541();
        for n in [1, 18, 25, 31] {
            let t = l.track(n).unwrap();
            for max in 2..9 {
                for skip in [vec![], vec![0], vec![3, 4, 16]] {
                    let wanted: Vec<u32> = (0..t.sectors).filter(|s| !skip.contains(s)).collect();
                    let sets = t.sets_of(&wanted, max, Spacing { step: 5, gap: 2 });
                    assert!(sets.iter().all(|s| s.len() <= max as usize && s.is_sorted()));
                    assert_eq!(sets.len(), wanted.len().div_ceil(max as usize));
                    let mut all = sets.concat();
                    all.sort();
                    assert_eq!(all, wanted);
                }
            }
        }
    }

    #[test]
    fn requests_of_some_sectors() {
        let l = commodore::d1541();
        let t = l.track(17).unwrap();
        let of = |t: &Track, sectors: &[u32], max, any_order| -> Vec<(u32, u32)> {
            t.requests_of(sectors, max, Access::Write, any_order).iter().map(|r| (r.first, r.count)).collect()
        };
        let all: Vec<u32> = (0..21).collect();
        assert_eq!(of(t, &[], 21, true), []);
        assert_eq!(of(t, &all, 21, true), [(0, 21)]);
        assert_eq!(of(t, &all, 21, false), [(0, 21)]);
        assert_eq!(of(t, &all, 8, true).iter().map(|r| r.1).sum::<u32>(), 21);
        // The first sectors of a file on an empty track are written in the file's order.
        assert_eq!(of(t, &[0, 8, 10, 18, 20], 21, true), [(0, 1), (10, 1), (20, 1), (8, 1), (18, 1)]);
        assert_eq!(of(t, &[0, 1, 2, 5, 12, 13], 21, true), [(0, 3), (12, 2), (5, 1)]);
        // A drive's DOS gets one at a time, in its own steps.
        assert_eq!(of(t, &[0, 1, 2, 6, 12], 21, false), [(0, 1), (6, 1), (12, 1), (1, 1), (2, 1)]);
        // Every other drive gets them in order.
        let l = commodore::d1581();
        assert_eq!(of(&l.tracks()[0], &[3, 4, 9, 39], 40, false), [(3, 2), (9, 1), (39, 1)]);
        let l = apple::sixteen();
        let all: Vec<u32> = (0..16).collect();
        assert_eq!(of(&l.tracks()[0], &all, 16, false), [(0, 16)]);
        assert!(of(&l.tracks()[0], &all[1..], 16, false).iter().all(|r| r.1 == 1));
    }

    #[test]
    fn a_step_reads_every_sector_once() {
        for sectors in [17, 18, 19, 21] {
            for step in 1..=sectors + 3 {
                let t = Track {
                    steps: Some(Steps { read: step, write: 1 }),
                    ..Track::new(1, None, sectors, 256)
                };
                assert_eq!(t.requests(t.all(), sectors, Access::Read, false), [t.all()]);
                assert_eq!(t.requests(t.all(), 1, Access::Write, false)[1].first, 1);
                let runs = t.requests(t.all(), 8, Access::Read, false);
                if step == 1 {
                    // The drive is ready for the next sector at once.
                    assert_eq!(runs.iter().map(|r| (r.first, r.count)).nth(1), Some((8, 8)));
                    continue;
                }
                assert!(runs.iter().all(|r| r.count == 1), "one request for each sector");
                let mut seen: Vec<u32> = runs.iter().map(|r| r.first).collect();
                assert_eq!(seen[1], if step % sectors == 0 { 1 } else { step % sectors });
                seen.sort();
                assert_eq!(seen, (0..sectors).collect::<Vec<_>>(), "{sectors} sectors, step {step}");
                let some = t.requests(Run { first: 3, count: 5 }, 4, Access::Read, false);
                let mut seen: Vec<u32> = some.iter().map(|r| r.first).collect();
                seen.sort();
                assert_eq!(seen, [3, 4, 5, 6, 7]);
            }
        }
    }
}

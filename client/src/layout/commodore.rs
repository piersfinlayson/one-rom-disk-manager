//! Commodore drives' disks, in the order of a D64, D67, D71, D80, D81, D82 or
//! D90.

use super::{Layout, Steps, Track};
use crate::fs::cbm::{FORMATS, Format};

const SECTOR_SIZE: usize = 256;

/// The zones of a side of a 5.25 inch disk: the last track of each, and the
/// sectors on each track.
pub(crate) const ZONES: [(u16, u32); 4] = [(17, 21), (24, 19), (30, 18), (35, 17)];

/// The same for DOS 1.
pub(crate) const ZONES_DOS_1: [(u16, u32); 4] = [(17, 21), (24, 20), (30, 18), (35, 17)];

/// The same for a side of an 8050's or 8250's disk.
pub(crate) const ZONES_8050: [(u16, u32); 4] = [(39, 29), (53, 27), (64, 25), (77, 23)];

/// Tracks on a side of an 8050's or 8250's disk.
pub(crate) const SIDE_8050: u16 = ZONES_8050[3].0;

/// Tracks of a D9060 and D9090, and the sectors each head has on one. The sectors
/// of a track are numbered through its heads.
pub(crate) const HARD_DISK_TRACKS: u16 = 153;
pub const HEAD_SECTORS: u16 = 32;

/// Tracks on a side of a 5.25 inch disk.
pub const SIDE: u16 = ZONES[3].0;

/// The steps of a 5.25 inch drive, with a request for each sector. With no delay
/// between requests 3 is the fastest. In MAME 6 is about 10 ms a sector slower
/// than the best step for a delay, and it stays fast with a delay of up to 40 ms.
/// A step that is too short for the delay costs up to 200 ms, a turn of the disk.
pub(crate) const STEPS: Steps = Steps { read: 6, write: 6 };

/// A 1581 reads an entire track into its own memory.
pub(crate) const IN_ORDER: Steps = Steps { read: 1, write: 1 };

/// The layout of a kind of disk. None for a disk that isn't Commodore's.
pub fn by_kind(kind: &str) -> Option<Layout> {
    FORMATS.iter().find(|f| f.layout == kind).map(of)
}

/// The layout of the disks in a row of CBM DOS's table.
fn of(format: &Format) -> Layout {
    let side = format.zones.last().expect("a disk has a zone").0;
    let (first, last) = format.tracks;
    let tracks = (first..=last).map(|t| {
        let zone = format.zones.iter().find(|z| (t - first) % side < z.0);
        let sectors = zone.expect("the last zone ends the side").1;
        Track { steps: format.io_steps, ..Track::new(t, None, sectors, SECTOR_SIZE) }
    });
    Layout::new(format.layout, tracks)
}

/// The layout of a kind of disk that has a row in CBM DOS's table.
pub fn named(kind: &str) -> Layout {
    by_kind(kind).expect("every kind has a row")
}

/// A D64 with 5 more tracks, which other DOSs write. A 1541's own DOS accesses
/// only the first 35, and the map of free sectors is of those.
pub fn d1541_40() -> Layout {
    let last = named("1541");
    let more = (SIDE + 1..=40).map(|t| Track { steps: Some(STEPS), ..Track::new(t, None, ZONES[3].1, SECTOR_SIZE) });
    Layout::new(last.kind, last.tracks().iter().cloned().chain(more))
}

/// Names for tests. The disks are the rows of CBM DOS's table.
#[cfg(test)]
mod rows {
    pub const D1541: &str = "1541";
    pub const D1571: &str = "1571";
    pub const D1581: &str = "1581";
    pub const D2040: &str = "2040";
    pub const D8050: &str = "8050";
    pub const D8250: &str = "8250";
    pub const D9060: &str = "D9060";
    pub const D9090: &str = "D9090";

    pub fn d1541() -> super::Layout {
        super::named("1541")
    }

    pub fn d1571() -> super::Layout {
        super::named("1571")
    }

    pub fn d1581() -> super::Layout {
        super::named("1581")
    }

    pub fn d2040() -> super::Layout {
        super::named("2040")
    }

    pub fn d8050() -> super::Layout {
        super::named("8050")
    }

    pub fn d8250() -> super::Layout {
        super::named("8250")
    }

    pub fn d9060() -> super::Layout {
        super::named("D9060")
    }

    pub fn d9090() -> super::Layout {
        super::named("D9090")
    }
}

#[cfg(test)]
pub use rows::*;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_1541_disk() {
        let l = d1541();
        assert_eq!((l.sectors(), l.bytes()), (683, 174_848));
        assert_eq!(l.longest_track(), 21);
        // The directory track's first sector is at $16500 of a D64.
        let t = l.track(18).unwrap();
        assert_eq!((t.offset, t.sectors, t.name().as_str()), (0x16500, 19, "18"));
        assert_eq!(l.track(35).unwrap().sectors, 17);
        assert!(l.track(36).is_none());
    }

    #[test]
    fn a_40_track_d64() {
        let l = d1541_40();
        assert_eq!((l.sectors(), l.bytes()), (768, 196_608));
        assert!(d1541().tracks().iter().zip(l.tracks()).all(|(a, b)| a == b));
        assert_eq!((l.track(36).unwrap().offset, l.track(40).unwrap().sectors), (174_848, 17));
    }

    #[test]
    fn a_1571_disk() {
        let l = d1571();
        assert_eq!((l.sectors(), l.bytes()), (1366, 349_696));
        // The second side's map of free sectors is at $41000 of a D71.
        assert_eq!(l.track(53).unwrap().offset, 0x41000);
        assert_eq!([36, 52, 53, 70].map(|t| l.track(t).unwrap().sectors), [21, 21, 19, 17]);
        assert!(d1541().tracks().iter().zip(l.tracks()).all(|(a, b)| a == b), "the first side is a 1541's disk");
    }

    #[test]
    fn a_1581_disk() {
        let l = d1581();
        assert_eq!((l.sectors(), l.bytes()), (3200, 819_200));
        // The header is at $61800 of a D81.
        assert_eq!(l.track(40).unwrap().offset, 0x61800);
    }

    #[test]
    fn ieee_488_disks() {
        let l = d2040();
        assert_eq!((l.sectors(), l.bytes()), (690, 176_640));
        assert_eq!([17, 18, 24, 25, 35].map(|t| l.track(t).unwrap().sectors), [21, 20, 20, 18, 17]);
        let (one, two) = (d8050(), d8250());
        assert_eq!((one.sectors(), one.bytes()), (2083, 533_248));
        assert_eq!((two.sectors(), two.bytes()), (4166, 1_066_496));
        assert!(one.tracks().iter().zip(two.tracks()).all(|(a, b)| a == b));
        assert_eq!([39, 40, 77, 78, 154].map(|t| two.track(t).unwrap().sectors), [29, 27, 23, 29, 23]);
        // The header is at $44E00 of a D80 and a D82.
        assert_eq!(one.track(39).unwrap().offset, 0x44E00);
        for (l, sectors, bytes) in [(d9060(), 19_584, 5_013_504), (d9090(), 29_376, 7_520_256)] {
            assert_eq!((l.sectors(), l.bytes()), (sectors, bytes));
            assert_eq!((l.tracks()[0].number, l.tracks().len()), (0, 153));
        }
    }
}

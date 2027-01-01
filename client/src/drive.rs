//! The disk drives, and what `or-dm` has about each.

use std::time::Duration;

use crate::cbm_dos::{Changes, FORMAT_LIMIT, FORMAT_LIMIT_77, FORMAT_LIMIT_HARD_DISK, Memory};
use crate::disk::Disk;
use crate::fs::apple::marks;
use crate::layout::{Layout, amiga, apple, commodore};
use crate::layout::commodore::named;
use crate::text;

/// A kind of drive. A Commodore drive that isn't in the table works with a disk
/// whose header the client recognises.
#[derive(Debug)]
pub struct Model {
    /// Its names in help and errors. One row can be several drives.
    pub names: &'static [&'static str],
    /// What follows a name.
    pub noun: &'static str,
    /// Text in its message after a reset. Other makers' DOS has the drive's
    /// number too, for example `JIFFYDOS 6.0 1581`. None of them for a drive
    /// without a DOS of its own.
    pub in_model: &'static [&'static str],
    /// The disks it reads and writes. It formats the first.
    pub layouts: &'static [fn() -> Layout],
    /// What the disks after the first are, when they aren't its usual ones.
    pub unusual: Option<&'static str>,
    /// The same disks with more tracks, which the drive can access although its DOS
    /// doesn't.
    pub larger: &'static [fn() -> Layout],
    /// Whether it has DOS 1. Its quick format drives the head against its stop, and a
    /// sector that was never written takes a turn of the disk or more for each try.
    pub dos1: bool,
    /// Whether it's a drive of blocks, which has no layout of tracks.
    pub blocks: bool,
    /// Another drive's disks, which it reads and can't write.
    pub also_reads: &'static [fn() -> Layout],
    pub format_limit: Duration,
    /// None for a drive whose memory addresses the client doesn't have.
    pub memory: Option<Memory>,
    /// The address of the ID that drive 0 last read from a sector's header. Drive 1's
    /// follows it.
    pub id: u16,
    /// None for a drive that doesn't record that the disk was changed.
    pub changes: Option<Changes>,
    /// Whether the drive keeps the map of a disk's free sectors when the computer is
    /// reset, as an IEEE-488 drive does. It writes the one it has to the disk.
    pub keeps_map: bool,
    /// For a drive that doesn't report a new disk, reads sectors that differ between disks.
    /// None from it is for a disk that can't be read.
    pub marks: Option<Marks>,
    /// The volume number in the headers of a track that is formatted when it's written. None
    /// for a drive whose tracks aren't.
    pub formats_as_written: Option<u8>,
}

/// Reads sectors that differ between disks.
pub type Marks = fn(&Disk) -> Option<Vec<u8>>;

pub static DRIVES: &[Model] = &[
    Model { names: &["Amiga"], layouts: &[amiga::dd, amiga::hd], ..SERIAL },
    Model {
        // V170 is a 1540's.
        names: &["1540", "1541", "1570"],
        in_model: &["1541", "1570", "V170"],
        layouts: &[|| named("1541")],
        larger: FORTY_TRACKS,
        memory: Some(MEMORY_1541),
        changes: CHANGES_1541,
        ..SERIAL
    },
    Model {
        names: &["1571"],
        in_model: &["1571"],
        layouts: &[|| named("1571"), || named("1541")],
        unusual: Some("a single-sided disk"),
        memory: Some(MEMORY_1541),
        changes: CHANGES_1541,
        ..SERIAL
    },
    Model {
        names: &["1581"],
        in_model: &["1581"],
        layouts: &[|| named("1581")],
        memory: Some(Memory { protect: (0x4001, 0x40), version: 0x006F }),
        changes: Some(Changes { flag: 0x0025, free_count: 0x02AA }),
        ..SERIAL
    },
    // The names the Disk Manager ROM identifies IEEE-488 drives by.
    Model { names: &["2040"], in_model: &["2040"], layouts: &[|| named("2040")], dos1: true, id: 0x008E, ..IEEE_488 },
    Model { names: &["2031"], in_model: &["2031"], layouts: &[|| named("1541")], larger: FORTY_TRACKS, changes: CHANGES_1541, ..IEEE_488 },
    Model { names: &["4040"], in_model: &["4040"], layouts: &[|| named("1541")], larger: FORTY_TRACKS, also_reads: &[|| named("2040")], ..IEEE_488 },
    Model { names: &["8050"], in_model: &["8050"], layouts: &[|| named("8050")], format_limit: FORMAT_LIMIT_77, changes: CHANGES_8050, ..IEEE_488 },
    Model { names: &["8250", "SFD-1001"], in_model: &["8250"], layouts: &[|| named("8250")], format_limit: FORMAT_LIMIT_77, changes: CHANGES_8050, ..IEEE_488 },
    Model { names: &["D9060"], in_model: &["D9060"], layouts: &[|| named("D9060")], format_limit: FORMAT_LIMIT_HARD_DISK, ..IEEE_488 },
    Model { names: &["D9090"], in_model: &["D9090"], layouts: &[|| named("D9090")], format_limit: FORMAT_LIMIT_HARD_DISK, ..IEEE_488 },
    Model { names: &["Disk II"], layouts: &[apple::sixteen, apple::thirteen], unusual: Some("13-sector disk"), marks: Some(marks), formats_as_written: Some(apple::VOLUME), ..SERIAL },
    Model { names: &["Apple II 3.5\""], blocks: true, ..SERIAL },
    Model { names: &["Apple II hard disk"], noun: "", blocks: true, ..SERIAL },
];

const FORTY_TRACKS: &[fn() -> Layout] = &[commodore::d1541_40];

const MEMORY_1541: Memory = Memory { protect: (0x1C00, 0x10), version: 0x0101 };
const CHANGES_1541: Option<Changes> = Some(Changes { flag: 0x001C, free_count: 0x02FC });
/// In DOS 2.5 and 2.7.
const CHANGES_8050: Option<Changes> = Some(Changes { flag: 0x10A6, free_count: 0x439F });

pub const SERIAL: Model = Model {
    names: &[],
    noun: " drive",
    in_model: &[],
    layouts: &[],
    unusual: None,
    larger: &[],
    dos1: false,
    blocks: false,
    also_reads: &[],
    format_limit: FORMAT_LIMIT,
    memory: None,
    id: 0x0012,
    changes: None,
    keeps_map: false,
    marks: None,
    formats_as_written: None,
};

const IEEE_488: Model = Model { keeps_map: true, ..SERIAL };

/// The first drive for disks with `l`.
pub fn of(l: &Layout) -> Option<&'static Model> {
    DRIVES.iter().find(|d| d.layouts.iter().any(|own| own().kind == l.kind))
}

/// The drives for disks of these kinds, for example `1571 drive` or `Disk II drive`.
/// `blocks` adds the drives of blocks.
pub fn for_disks(kinds: &[&str], blocks: bool) -> String {
    let (mut usual, mut others) = (Vec::new(), Vec::new());
    for drive in DRIVES {
        let at = drive.layouts.iter().position(|l| kinds.contains(&l().kind));
        match (at, drive.unusual) {
            (Some(n), Some(what)) if n > 0 => others.push(format!("{what} in a {}{}", drive.names[0], drive.noun)),
            (Some(_), _) => usual.extend(drive.names.iter().map(|&n| (n, drive.noun))),
            _ => {}
        }
    }
    let mut all: Vec<String> = Vec::new();
    if let Some(&(_, noun)) = usual.last() {
        let names: Vec<String> = usual.iter().map(|(n, _)| n.to_string()).collect();
        all.push(format!("{}{noun}", text::or_list(&names)));
    }
    if blocks {
        all.extend(DRIVES.iter().filter(|d| d.blocks).map(|d| format!("{}{}", d.names[0], d.noun)));
        return text::or_list(&all);
    }
    match all.is_empty() {
        true => text::or_list(&others),
        false => all.into_iter().chain(others.iter().map(|o| format!("or {o}"))).collect::<Vec<_>>().join(", "),
    }
}

/// One side of a two-sided disk, as the drive that has a mode for it writes it.
pub fn one_side(two: &Layout) -> Option<Layout> {
    DRIVES.iter().find(|d| d.layouts.first().is_some_and(|l| l() == *two))?.layouts.get(1).map(|l| l())
}

/// The drive with a mode for one side of its disks, and the kind of disk that mode
/// writes.
fn one_sided() -> (&'static str, &'static str) {
    let drive = DRIVES.iter().find(|d| d.layouts.len() > 1 && !d.in_model.is_empty()).expect("there is one");
    (drive.names[0], (drive.layouts[1])().kind)
}

/// The help of `--single-sided`, which starts with what the command does.
pub fn single_sided_help(does: &str) -> String {
    let (drive, disk) = one_sided();
    format!("{does} a single side of the disk in a {drive} drive, for use in a {disk} drive")
}

/// `--single-sided` with a disk that isn't in the drive with that mode.
pub fn single_sided_required() -> String {
    format!("--single-sided requires a {} drive", one_sided().0)
}

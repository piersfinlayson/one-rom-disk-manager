//! Floppy disk commands: copies of entire disks to and from an image file and
//! between floppy disks, a test of every track, and formatting.

use std::collections::{BTreeMap, HashSet};
use std::io::{self, IsTerminal, Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::Arc;

use crate::backend::{Backend, Copied, Fault, FileBackend, Pattern};
use crate::blocks;
use crate::cbm_dos::{self, dos_mismatch};
use crate::codes::{COPY_TRACK, DRIVE_COMMAND, FORMAT_TRACK, NO_DATA};
use crate::disk::Disk;
use crate::files::{self, Progress, floppy_name};
#[cfg(test)]
#[cfg(all(test, unix))]
pub use crate::fs::options::Fs;
use crate::fs::{self, Medium, Place};
use crate::fs::cbm;
use crate::layout::apple;
use crate::hard_disk::{self, Skipped};
use crate::drive;
use crate::image::{self, Format, NO_ERROR};
use crate::layout::{Access, Layout, Run, Track, commodore};
use crate::pipe::{self, Drive};
use crate::stop;
use crate::volume::{self, NotFormatted, Options, Volume};

/// What the disk's DOS has for commands on an entire disk.
fn medium(l: &Layout) -> Option<&'static dyn Medium> {
    fs::of(l).and_then(|d| d.medium())
}

/// The layout of the disk in a floppy drive, or of an image of one.
fn layout_of(disk: &Disk) -> Result<Layout, String> {
    disk.layout().ok_or_else(|| format!("{}: no disk", floppy_name(disk)))
}

/// `l`, or the layout with 40 tracks if the disk has them. The first of the tracks
/// that a drive's DOS doesn't access is read to find out.
fn with_forty_tracks(disk: &Disk, l: Layout) -> io::Result<Layout> {
    let Some(larger) = forty_tracks(disk)?.filter(|larger| larger.kind == l.kind) else { return Ok(l) };
    let track = &larger.tracks()[l.tracks().len()];
    set_layout(disk, &larger)?;
    let (_, unread) = read_track(disk, track)?;
    if (unread.len() as u32) < track.sectors {
        return Ok(larger);
    }
    set_layout(disk, &l)?;
    Ok(l)
}

/// The layout with 40 tracks if the disk's drive can access them.
fn forty_tracks(disk: &Disk) -> io::Result<Option<Layout>> {
    disk.raw(|b| Ok(b.forty_tracks()))
}

fn set_layout(disk: &Disk, l: &Layout) -> io::Result<()> {
    disk.raw(|b| {
        b.set_layout(l.clone());
        Ok(())
    })
}

/// The layout a disk has once it has been formatted. A drive with its own DOS
/// formats every disk the same way, but for a 1571 with `single_sided` set. Any
/// other drive's is that of the disk.
fn layout_to_format(disk: &Disk, single_sided: bool) -> Result<Layout, String> {
    let current = layout_of(disk)?;
    if single_sided {
        let mut all = disk.layouts().into_iter();
        let two = all.next().filter(cbm::is_two_sided);
        return two.and_then(|_| all.next()).ok_or_else(drive::single_sided_required);
    }
    Ok(disk.layouts().into_iter().next().unwrap_or(current))
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct Unread {
    /// Counted from 0 on its track.
    sector: u32,
    /// The number of the error of a drive with its own DOS.
    error: Option<u8>,
}

impl Unread {
    /// The byte a D64, D71 or D81 has for the sector: the drive controller's code
    /// for the error. Those of DOS errors 20 to 29 follow each other. A drive
    /// that didn't reply has the code of 74, drive not ready.
    fn code(&self) -> u8 {
        const NOT_READY: u8 = 15;
        match self.error {
            Some(n @ 20..=29) => n - 18,
            _ => NOT_READY,
        }
    }
}

/// Reads sectors of a track into `buf`. A sector that can't be read is left as
/// it is in `buf` and added to `bad`. After a
/// drive failure the sectors before the failed one are read again, since the
/// failure response doesn't contain them, and the rest after it.
fn read_sectors(b: &mut dyn Backend, track: &Track, run: Run, buf: &mut [u8], bad: &mut Vec<Unread>) -> io::Result<()> {
    if run.count == 0 {
        return Ok(());
    }
    match b.read(track.first + run.first as u64, buf) {
        Ok(()) => Ok(()),
        Err(e) => match Fault::of(&e) {
            Some(Fault::Drive { done: Some(done), message, .. }) if (done as u32) < run.count => {
                let done = done as u32;
                let (before, rest) = buf.split_at_mut(done as usize * track.sector_size);
                read_sectors(b, track, Run { count: done, ..run }, before, bad)?;
                bad.push(Unread { sector: run.first + done, error: cbm_dos::number(&message) });
                let after = Run {
                    first: run.first + done + 1,
                    count: run.count - done - 1,
                };
                read_sectors(b, track, after, &mut rest[track.sector_size..], bad)
            }
            _ => Err(e),
        },
    }
}

/// The free sectors of a disk whose format doesn't write them, or no sectors for any other.
/// One that has never been written fails as one that has no data. A sector whose data is lost can fail in the same way, so there are none
/// when the map is damaged or can't be read.
fn may_be_unwritten(disk: &Arc<Disk>, l: &Layout) -> HashSet<Place> {
    medium(l).map(|m| m.unwritten(disk, l)).unwrap_or_default()
}

/// Reads a track. Returns its data, with zeros for sectors that can't be read,
/// and the sectors that couldn't.
fn read_track(disk: &Disk, track: &Track) -> io::Result<(Vec<u8>, Vec<Unread>)> {
    read_track_without(disk, track, &[], &HashSet::new())
}

/// Whether a sector failed because it has a header and no data.
fn has_no_data(fault: &Fault) -> bool {
    match fault {
        Fault::Drive { status, message, .. } => *status == NO_DATA || cbm_dos::number(message) == Some(cbm_dos::NO_DATA),
        _ => false,
    }
}

/// Reads a free sector into `to`, which stays as it is for one that has never been
/// written. Each try of one takes a turn of the disk or more, so in a 2040 it has one
/// try, and another in case a weak disk's data is there. Any other drive makes all its
/// tries the first time. False if it has to be read with all the drive's tries.
fn read_free(b: &mut dyn Backend, track: &Track, one: Run, to: &mut [u8]) -> io::Result<bool> {
    let dos1 = b.model().is_some_and(|m| m.dos1);
    for _ in 0..if dos1 { 2 } else { 1 } {
        match b.read_once(track.first + one.first as u64, to).map_err(|e| (Fault::of(&e), e)) {
            Err((Some(fault), _)) if has_no_data(&fault) => {}
            Err((Some(Fault::Drive { .. }), _)) => return Ok(false),
            r => return r.map(|()| true).map_err(|(_, e)| e),
        }
    }
    Ok(true)
}

/// The same for the sectors that aren't in `skip`, which are zeros in the data. So is a
/// sector of `unwritten` that has never been written, and it isn't one that couldn't be
/// read.
fn read_track_without(
    disk: &Disk,
    track: &Track,
    skip: &[u32],
    unwritten: &HashSet<Place>,
) -> io::Result<(Vec<u8>, Vec<Unread>)> {
    let free: Vec<u32> =
        (0..track.sectors).filter(|n| unwritten.contains(&(track.number, track.first_sector + *n as u16))).collect();
    let mut data = vec![0u8; track.bytes()];
    let mut bad = Vec::new();
    disk.raw(|b| {
        // A Disk II reads an entire track as quickly as a sector, so that is tried first.
        let others = if track.headers.is_some() { skip.to_vec() } else { [skip, &free].concat() };
        let wanted: Vec<u32> = (0..track.sectors).filter(|s| !others.contains(s)).collect();
        let runs = match b.sets_for(track, &wanted, Access::Read)? {
            Some(sets) => {
                let mut left = Vec::new();
                for set in sets {
                    stop::check()?;
                    match b.read_set(track, &set) {
                        Ok(sectors) => {
                            for (&first, sector) in set.iter().zip(sectors.chunks(track.sector_size)) {
                                data[bytes_of(track, Run { first, count: 1 })].copy_from_slice(sector);
                            }
                        }
                        Err(e) if matches!(Fault::of(&e), Some(Fault::Drive { .. })) => {
                            left.extend(set.iter().map(|&first| Run { first, count: 1 }));
                        }
                        Err(e) => return Err(e),
                    }
                }
                left
            }
            None => runs_without(track, &others).into_iter().flat_map(|r| b.requests_for(track, r, Access::Read)).collect(),
        };
        let mut read = |b: &mut dyn Backend, run: Run| {
            stop::check()?;
            let to = &mut data[bytes_of(track, run)];
            // The Disk Manager ROM chooses the order it reads these in, so
            // which sectors came before a failure isn't known.
            if !track.in_order() && run.count > 1 {
                return match b.read(track.first + run.first as u64, to) {
                    Err(e) if matches!(Fault::of(&e), Some(Fault::Drive { .. })) => Ok(false),
                    r => r.map(|()| true),
                };
            }
            if free.contains(&run.first) && read_free(b, track, run, to)? {
                return Ok(true);
            }
            read_sectors(b, track, run, to, &mut bad).map(|()| true)
        };
        for run in runs {
            if !read(b, run)? {
                for one in track.singly(run, Access::Read) {
                    read(b, one)?;
                }
            }
        }
        if track.headers.is_none() {
            for one in track.singly(track.all(), Access::Read) {
                if free.contains(&one.first) && !skip.contains(&one.first) {
                    read(b, one)?;
                }
            }
        }
        Ok(())
    })?;
    bad.sort_by_key(|b| b.sector);
    for b in &bad {
        let at = b.sector as usize * track.sector_size;
        data[at..at + track.sector_size].fill(0);
    }
    Ok((data, bad))
}

/// The bytes of `run` in the data of its track.
fn bytes_of(track: &Track, run: Run) -> std::ops::Range<usize> {
    let at = run.first as usize * track.sector_size;
    at..at + run.count as usize * track.sector_size
}

/// The part of a track that a drive couldn't write.
#[derive(Clone, Debug, PartialEq)]
enum Unwritten {
    /// The entire track, for a drive that writes a track at once.
    Track,
    /// Sectors counted from 0 on the track.
    Sectors(Vec<u32>),
}

/// Writes `run` of a track's `data` in one request. After a failure of a drive
/// that writes one sector at a time, returns every sector of `run`.
fn write_run(b: &mut dyn Backend, track: &Track, run: Run, data: &[u8]) -> io::Result<Option<Unwritten>> {
    let Err(e) = b.write(track.first + run.first as u64, &data[bytes_of(track, run)]) else {
        return Ok(None);
    };
    match Fault::of(&e) {
        Some(Fault::Drive {
            place: Some((_, Some(_))),
            ..
        }) => Ok(Some(Unwritten::Sectors((run.first..run.first + run.count).collect()))),
        Some(Fault::Drive { .. }) => Ok(Some(Unwritten::Track)),
        _ => Err(e),
    }
}

/// The runs of sectors on a track that don't have any of `skip` in them.
fn runs_without(track: &Track, skip: &[u32]) -> Vec<Run> {
    let mut runs: Vec<Run> = Vec::new();
    for s in (0..track.sectors).filter(|s| !skip.contains(s)) {
        match runs.last_mut() {
            Some(r) if r.first + r.count == s => r.count += 1,
            _ => runs.push(Run { first: s, count: 1 }),
        }
    }
    runs
}

/// Writes a track but for the sectors in `skip`. Returns the part of it that the drive
/// couldn't write.
fn write_track(disk: &Disk, track: &Track, data: &[u8], skip: &[u32]) -> io::Result<Option<Unwritten>> {
    let mut bad = Vec::new();
    let whole = disk.raw(|b| {
        let wanted: Vec<u32> = (0..track.sectors).filter(|s| !skip.contains(s)).collect();
        if let Some(sets) = b.sets_for(track, &wanted, Access::Write)? {
            for set in sets {
                stop::check()?;
                let sectors: Vec<&[u8]> = set.iter().map(|&s| &data[bytes_of(track, Run { first: s, count: 1 })]).collect();
                match b.write_set(track, &set, &sectors.concat()) {
                    Err(e) if matches!(Fault::of(&e), Some(Fault::Drive { place: Some((_, Some(_))), .. })) => {
                        // Which of them were written isn't known.
                        for &first in &set {
                            stop::check()?;
                            if write_run(b, track, Run { first, count: 1 }, data)?.is_some() {
                                bad.push(first);
                            }
                        }
                    }
                    r => r?,
                }
            }
            return Ok(false);
        }
        let runs = runs_without(track, skip);
        for run in runs.into_iter().flat_map(|r| b.requests_for(track, r, Access::Write)).collect::<Vec<_>>() {
            stop::check()?;
            match write_run(b, track, run, data)? {
                None => {}
                Some(Unwritten::Track) => return Ok(true),
                Some(Unwritten::Sectors(s)) if run.count == 1 => bad.extend(s),
                // Which of the other sectors were written isn't known.
                Some(Unwritten::Sectors(_)) => {
                    for one in track.singly(run, Access::Write) {
                        stop::check()?;
                        match write_run(b, track, one, data)? {
                            None => {}
                            Some(Unwritten::Track) => return Ok(true),
                            Some(Unwritten::Sectors(s)) => bad.extend(s),
                        }
                    }
                }
            }
        }
        Ok(false)
    })?;
    bad.sort();
    Ok(match (whole, bad.is_empty()) {
        (true, _) => Some(Unwritten::Track),
        (false, false) => Some(Unwritten::Sectors(bad)),
        (false, true) => None,
    })
}

/// Formats the tracks of a disk as they are written, for a drive that writes only to a
/// track that is formatted.
struct Formatter<'a> {
    disk: &'a Disk,
    /// Whether a track of the disk can require formatting.
    applies: bool,
    /// Whether the tracks aren't formatted. Trying to write to one takes several seconds, so
    /// once a track has required it the rest are formatted first.
    blank: bool,
    volume: u8,
}

impl<'a> Formatter<'a> {
    fn new(disk: &'a Disk, l: &Layout) -> io::Result<Self> {
        let new = drive::of(l).and_then(|d| d.formats_as_written).filter(|_| disk.supports(FORMAT_TRACK));
        let Some(new) = new else { return Ok(Self { disk, applies: false, blank: false, volume: 0 }) };
        let volume = disk.raw(|b| b.sector_id())?[1];
        let blank = volume == 0;
        Ok(Self { disk, applies: true, blank, volume: if blank { new } else { volume } })
    }

    /// Formats a track. False if it can't be.
    fn format(&self, track: &Track) -> io::Result<bool> {
        match self.disk.raw(|b| b.format_track(track, [0, self.volume])) {
            Err(e) if matches!(Fault::of(&e), Some(Fault::Drive { .. })) => Ok(false),
            r => r.map(|()| true),
        }
    }

    /// Before a track is written.
    fn before(&self, track: &Track) -> io::Result<()> {
        if self.blank {
            self.format(track)?;
        }
        Ok(())
    }

    /// After one couldn't be. Whether it has been formatted, to be written again.
    fn after(&mut self, track: &Track) -> io::Result<bool> {
        let again = self.applies && !self.blank && self.format(track)?;
        self.blank |= again;
        Ok(again)
    }

    fn write(&mut self, track: &Track, data: &[u8], skip: &[u32]) -> io::Result<Option<Unwritten>> {
        self.before(track)?;
        match write_track(self.disk, track, data, skip)? {
            Some(_) if self.after(track)? => write_track(self.disk, track, data, skip),
            r => Ok(r),
        }
    }
}

/// The message for a failure, against the drive.
pub fn fail(disk: &Disk, e: &io::Error) -> String {
    match e.kind() {
        io::ErrorKind::Interrupted => format!("{}: stopped", floppy_name(disk)),
        io::ErrorKind::NotConnected => e.to_string(),
        _ if matches!(Fault::of(e), Some(Fault::Drive { .. } | Fault::Hung { .. } | Fault::Disk(_))) => e.to_string(),
        _ => format!("{}: {}", floppy_name(disk), crate::text::os(e)),
    }
}

/// `dev`, a disk's name, in a sentence. A drive's number alone would read as a count,
/// so it is `drive 8`.
pub fn in_sentence(disk: &Disk, dev: &str) -> String {
    match disk.floppy() {
        Some(n) if pipe::unit(n).0.parse::<u8>().is_ok() => format!("drive {n}"),
        _ => dev.to_string(),
    }
}

/// The same at the start of a sentence.
fn drive_name(disk: &Disk, dev: &str) -> String {
    in_sentence(disk, dev).replacen("drive ", "Drive ", 1)
}

/// `why`, a failure, followed by `state`, how it leaves the disk. What to do about the
/// failure, its second line, stays last.
pub fn with_state(why: String, state: String) -> String {
    match why.split_once('\n') {
        Some((why, action)) => format!("{why}\n{state}\n{action}"),
        None => format!("{why}\n{state}"),
    }
}

/// How a format or a test that didn't finish leaves the disk. A 5.25 inch Commodore
/// drive returns the same error for no disk.
pub fn erased(disk: &Disk, dev: &str) -> String {
    let name = drive_name(disk, dev);
    if name == dev { format!("{dev} partially erased.") } else { format!("{name} may be partially erased.") }
}

/// The disk as a question identifies it, for example `DF0 (Volume: Workbench3.1)`.
/// `readable` is false for a disk its drive couldn't read, which can take the
/// drive 15 seconds to find again.
pub fn describe(disk: &Arc<Disk>, readable: bool) -> String {
    describe_as(disk, in_sentence(disk, &floppy_name(disk)), readable)
}

fn describe_as(disk: &Arc<Disk>, name: String, readable: bool) -> String {
    match readable.then(|| volume::name(disk)).flatten() {
        Some(v) => format!("{name} (Volume: {v})"),
        None => name,
    }
}

/// The disk as `format` identifies it, for example `DF0 (existing volume: Work)`.
fn to_format(disk: &Arc<Disk>, name: String, readable: bool) -> String {
    match readable.then(|| volume::name(disk)).flatten() {
        Some(v) => format!("{name} (existing volume: {v})"),
        None => name,
    }
}

/// Checks that the disk isn't write-protected. Returns whether its drive can
/// write to it without formatting it first, which a drive with its own DOS
/// can't do to an unformatted disk.
pub fn check_writable(disk: &Disk) -> Result<bool, String> {
    let m = disk.media().map_err(|e| fail(disk, &e))?;
    if m.write_protected {
        return Err(format!("{}: write-protected", floppy_name(disk)));
    }
    Ok(m.unreadable.is_none())
}

/// Checks that the disk isn't write-protected, in a drive whose sensor the client can't
/// read, before anything on the disk changes. The header sector is written back unchanged
/// to find out, because the drive's own format returns the error of an unformatted disk.
/// An error that isn't about protection is left for what is done next, unless the drive
/// has stopped answering.
pub fn check_protected(disk: &Disk) -> Result<(), String> {
    if !disk.supports(DRIVE_COMMAND) {
        return Ok(());
    }
    let r = disk.raw(|b| {
        let Some(l) = b.layout().filter(|_| !b.detects_protection()) else { return Ok(()) };
        let Some(header) = medium(&l).and_then(|m| m.rewritten(&l)) else { return Ok(()) };
        let mut data = vec![0; b.sector_size()];
        b.read(header, &mut data)?;
        b.write(header, &data)
    });
    match r {
        Err(e) if matches!(Fault::of(&e), Some(Fault::WriteProtected | Fault::Hung { .. })) => Err(fail(disk, &e)),
        _ => Ok(()),
    }
}

/// Checks that a drive with its own DOS can read the disk. A disk whose
/// directory it can't read can have other sectors that it can.
fn check_readable(disk: &Disk) -> Result<(), String> {
    if let Some(l) = disk.layout().filter(|l| drive::of(l).is_some_and(|d| d.formats_as_written.is_some())) {
        return check_formatted(disk, &l);
    }
    if !disk.supports(DRIVE_COMMAND) {
        return Ok(());
    }
    let Some(why) = disk.media().map_err(|e| fail(disk, &e))?.unreadable else {
        return Ok(());
    };
    // The drive found sectors on the directory track.
    if !matches!(cbm_dos::number(&why), Some(cbm_dos::NO_HEADER | cbm_dos::NO_SYNC | cbm_dos::BAD_HEADER)) {
        return Ok(());
    }
    let first = disk.raw(|b| b.read(0, &mut vec![0; b.sector_size()]));
    match first.map_err(|e| (Fault::of(&e), e)) {
        // The drive found the sector's header, so the disk is formatted.
        Err((Some(fault), _)) if has_no_data(&fault) => Ok(()),
        Err((Some(Fault::Drive { .. }), _)) => Err(fail(disk, &Fault::Unreadable(why).error())),
        Err((_, e)) => Err(fail(disk, &e)),
        Ok(()) => Ok(()),
    }
}

/// Checks that a Disk II has a formatted disk. It has nothing that detects an empty drive,
/// where every sector would fail after several tries. One sector at the start of a track is
/// enough to detect a formatted disk.
fn check_formatted(disk: &Disk, l: &Layout) -> Result<(), String> {
    let r = (|| -> io::Result<bool> {
        if disk.raw(|b| b.sector_id())?[1] != 0 {
            return Ok(true);
        }
        let last = l.tracks().len() - 1;
        for track in [0, last / 2, last].map(|n| &l.tracks()[n]) {
            stop::check()?;
            match disk.raw(|b| b.read(track.first, &mut vec![0; track.bytes()])) {
                Ok(()) => return Ok(true),
                Err(e) => match Fault::of(&e) {
                    Some(fault) if has_no_data(&fault) => return Ok(true),
                    Some(Fault::Drive { done: Some(0), .. }) => {}
                    Some(Fault::Drive { .. }) => return Ok(true),
                    _ => return Err(e),
                },
            }
        }
        Ok(false)
    })();
    match r {
        Ok(true) => Ok(()),
        Ok(false) => Err(format!("{}: disk missing or unreadable", floppy_name(disk))),
        Err(e) => Err(fail(disk, &e)),
    }
}

/// The format `file`'s extension selects, and the one of `layouts` it is for.
/// Fails when it isn't for any of them.
fn format_for(disk: &Disk, layouts: &[Layout], file: &Path) -> Result<(&'static Format, Layout), String> {
    if let Some(f) = image::for_file(file)
        && let Some(l) = layouts.iter().find(|l| f.holds(l))
    {
        return Ok((f, l.clone()));
    }
    let names: Vec<String> = layouts.iter().flat_map(image::for_layout).map(|f| format!(".{}", f.extension)).collect();
    let names = match &names[..] {
        [] => return Err(format!("{}: no image format for this disk", floppy_name(disk))),
        [one] => one.clone(),
        [first @ .., last] => format!("{} or {last}", first.join(", ")),
    };
    let drive = in_sentence(disk, &floppy_name(disk));
    Err(format!("{}: {names} file required for {drive}", file.display()))
}

/// Reads the floppy to an image file. Returns false if any sector couldn't be
/// read. Those are zeros in the file, and a Commodore disk's file then has an
/// error for each sector after them all.
pub fn read_disk(disk: &Arc<Disk>, file: &Path, yes: bool) -> Result<bool, String> {
    if blocks::is_blocks(disk) {
        return blocks::read_disk(disk, file, yes);
    }
    let l = layout_of(disk)?;
    let (format, _) = format_for(disk, std::slice::from_ref(&l), file)?;
    check_readable(disk)?;
    if file.exists() && !yes && !files::ask(&format!("Replace {}?", file.display()))? {
        println!("Skipped {}", file.display());
        return Ok(true);
    }
    let read_failed = |e: io::Error| match e.kind() {
        io::ErrorKind::Interrupted => "Read aborted.".to_string(),
        _ => fail(disk, &e),
    };
    let l = with_forty_tracks(disk, l).map_err(read_failed)?;
    let name = file.file_name().map_or_else(|| file.display().to_string(), |n| n.to_string_lossy().into_owned());
    let mut out = std::fs::File::create(file).map_err(|e| format!("{}: {}", file.display(), crate::text::os(&e)))?;
    let mut progress = Progress::new(&name, l.bytes());
    let mut bad = Vec::new();
    let mut errors = vec![NO_ERROR; l.sectors() as usize];
    let listed = hard_disk::listed(disk, &l).unwrap_or_default();
    let unwritten = may_be_unwritten(disk, &l);
    let r = (|| -> io::Result<()> {
        for track in l.tracks() {
            stop::check()?;
            let (data, unread) = read_track_without(disk, track, &listed.on(track), &unwritten)?;
            for u in unread {
                errors[track.first as usize + u.sector as usize] = u.code();
                bad.push((track, u.sector));
            }
            out.write_all(&format.image_order(&data, track.sector_size))?;
            progress.add(data.len());
        }
        if !listed.is_empty() {
            let mut data = std::fs::read(file)?;
            bad.extend(read_used(disk, &l, &listed, &mut data)?);
            bad.sort_by_key(|(track, sector)| (track.number, *sector));
            out.seek(SeekFrom::Start(0))?;
            out.write_all(&data)?;
        }
        if format.has_errors() && !bad.is_empty() {
            out.write_all(&errors)?;
        }
        out.flush()
    })();
    progress.end();
    if let Err(e) = r {
        drop(out);
        let _ = std::fs::remove_file(file);
        return Err(read_failed(e));
    }
    Ok(report_bad_sectors(&file.display().to_string(), &l, &bad))
}

/// Reads the blocks of `listed` that something on the disk uses into `data`, the disk's
/// image with zeros for them. Returns those that can't be read.
fn read_used<'a>(disk: &Disk, l: &'a Layout, listed: &Skipped, data: &mut [u8]) -> io::Result<Vec<(&'a Track, u32)>> {
    let mut unread = Vec::new();
    let mut tried = Vec::new();
    loop {
        // One that can be read can have the place of another.
        let used = hard_disk::used(data, l, disk.sector_size(), listed);
        let Some(&next) = used.iter().find(|p| !tried.contains(*p)) else { return Ok(unread) };
        tried.push(next);
        stop::check()?;
        let track = l.track(next.0).expect("a track of the layout");
        let run = Run { first: next.1 as u32, count: 1 };
        let at = track.offset as usize;
        let to = &mut data[at..at + track.bytes()][bytes_of(track, run)];
        let mut bad = Vec::new();
        disk.raw(|b| read_sectors(b, track, run, to, &mut bad))?;
        unread.extend(bad.iter().map(|u| (track, u.sector)));
    }
}

/// Lists the sectors that couldn't be read, counted from 0 on their tracks,
/// against `name`. Returns true when there are none.
fn report_bad_sectors(name: &str, l: &Layout, bad: &[(&Track, u32)]) -> bool {
    if bad.is_empty() {
        return true;
    }
    println!("{name}: {} of {} sectors read", l.sectors() - bad.len() as u64, l.sectors());
    // Track 0 sector 10 of many 13-sector disks is a 16-sector one, which starts the disk in
    // a 16-sector drive. A copy doesn't have it.
    let (boot, bad): (Vec<_>, Vec<_>) = bad
        .iter()
        .copied()
        .partition(|&(t, s)| l.kind == apple::THIRTEEN && t.number == 0 && t.first_sector as u32 + s == 10);
    if !boot.is_empty() {
        println!("Warning: This is a 13-sector disk. The copy won't boot in a 16-sector drive.");
    }
    if !bad.is_empty() {
        println!("Bad sectors (zero-filled): {}", sector_list(&bad));
    }
    bad.is_empty()
}

/// `135 (track 6 side 0 sector 3), 136 (track 6 side 0 sector 4)`.
fn sector_list(sectors: &[(&Track, u32)]) -> String {
    let list: Vec<String> = sectors
        .iter()
        .map(|&(t, s)| format!("{} (track {} sector {})", t.first + s as u64, t.name(), t.first_sector as u32 + s))
        .collect();
    list.join(", ")
}

/// Writes an image file to the floppy, then with `verify` compares the disk with
/// it. Returns false if any of it couldn't be written or isn't the same.
pub fn write_disk(disk: &Arc<Disk>, file: &Path, yes: bool, verify: bool) -> Result<bool, String> {
    if blocks::is_blocks(disk) {
        return blocks::write_disk(disk, file, yes, verify);
    }
    let current = layout_of(disk)?;
    let (format, mut l) = format_for(disk, &disk.layouts(), file)?;
    let data = std::fs::read(file).map_err(|e| format!("{}: {}", file.display(), crate::text::os(&e)))?;
    let larger = forty_tracks(disk).map_err(|e| fail(disk, &e))?;
    let larger_layout = larger.filter(|other| other.kind == l.kind);
    if let Some(larger) = larger_layout.clone().filter(|other| format.size_is(other, data.len() as u64)) {
        l = larger;
    }
    if !format.size_is(&l, data.len() as u64) {
        let layouts: Vec<Layout> = [Some(l), larger_layout].into_iter().flatten().collect();
        return Err(format!("{}: {}", file.display(), format.size_required(&layouts)));
    }
    let data = match l.sector_size() {
        Some(size) => image::of_data(format, &data).layout_order(&data, size),
        None => data,
    };
    let readable = check_writable(disk)?;
    if !yes && !files::ask(&format!("Overwrite {}?", describe(disk, readable)))? {
        println!("Cancelled.");
        return Ok(true);
    }
    prepare(disk, &current, readable, &l, |n, size| {
        let at = n as usize * size;
        Ok(data[at..at + size].to_vec())
    })?;
    let (data, skipped) = hard_disk::fit(disk, &l, data).map_err(|e| fail(disk, &e))?;
    let written = write_tracks(disk, &l, &data, &skipped)?;
    hard_disk::write_places(disk, &l, &data).map_err(|e| fail(disk, &e))?;
    let verified = !verify || verify_disk(disk, &l, &data, &skipped)?;
    Ok(written && verified)
}

/// Reads the entire disk and compares it with `data`, which can have more after
/// the disk's bytes. Returns false if a sector differs or can't be read.
fn verify_disk(disk: &Disk, l: &Layout, data: &[u8], skipped: &Skipped) -> Result<bool, String> {
    let mut status = Status::new();
    let r = verify_tracks(disk, l, data, skipped, &mut status);
    status.end();
    let bad = r.map_err(|e| match e.kind() {
        io::ErrorKind::Interrupted => "Verify aborted.".to_string(),
        _ => fail(disk, &e),
    })?;
    println!("{}: {}", floppy_name(disk), if bad.is_empty() { "passed" } else { "failed" });
    for line in &bad {
        println!("{line}");
    }
    Ok(bad.is_empty())
}

/// Returns a line for each track that isn't the same as in `data`.
fn verify_tracks(disk: &Disk, l: &Layout, data: &[u8], skipped: &Skipped, status: &mut Status) -> io::Result<Vec<String>> {
    let name = floppy_name(disk);
    let mut lines = Vec::new();
    for (_, track) in tracks_to_write(l) {
        stop::check()?;
        status.show(format!("{name}: verifying track {}", track.name()));
        let (got, unread) = read_track(disk, track)?;
        // A bad block fails when the image has data in it.
        let lost = skipped.lost_on(track);
        let skip: Vec<u32> = skipped.on(track).into_iter().filter(|s| !lost.contains(s)).collect();
        let unreadable: Vec<u32> = unread.iter().map(|u| u.sector).filter(|s| !skip.contains(s)).collect();
        let want = &data[track.offset as usize..][..track.bytes()];
        let differs: Vec<u32> = (0..track.sectors)
            .filter(|s| !unreadable.contains(s) && !skip.contains(s))
            .filter(|&s| {
                let sector = bytes_of(track, Run { first: s, count: 1 });
                got[sector.clone()] != want[sector]
            })
            .collect();
        let on_disk = |s: Vec<u32>| s.into_iter().map(|s| track.first_sector as u32 + s).collect::<Vec<_>>();
        if let Some(what) = not_verified(&on_disk(unreadable), &on_disk(differs)) {
            lines.push(format!("Track {}: {what}", track.name()));
        }
    }
    Ok(lines)
}

/// `sector 3 unreadable, sectors 4, 5 mismatch`. None when there are none.
fn not_verified(unreadable: &[u32], differs: &[u32]) -> Option<String> {
    let mut what = Vec::new();
    if !unreadable.is_empty() {
        what.push(format!("{} unreadable", sectors(unreadable)));
    }
    if !differs.is_empty() {
        what.push(format!("{} mismatch", sectors(differs)));
    }
    (!what.is_empty()).then(|| what.join(", "))
}

/// Prepares a disk for a copy with layout `l` to be written to it. A drive with
/// its own DOS writes only to tracks that are formatted, so a disk that is
/// unformatted or has fewer tracks is formatted first. It gets the ID of the
/// disk copied, whose header sector `read` returns. `current` is the disk's
/// layout.
fn prepare(
    disk: &Disk,
    current: &Layout,
    readable: bool,
    l: &Layout,
    read: impl FnOnce(u64, usize) -> io::Result<Vec<u8>>,
) -> Result<(), String> {
    let dev = floppy_name(disk);
    // A drive's DOS formats only the tracks of its own layout.
    let own = commodore::by_kind(l.kind).filter(|own| own.tracks().len() < l.tracks().len());
    if let Some(own) = own {
        prepare(disk, current, readable, &own, read)?;
        return format_more_tracks(disk, &own, l).map_err(|e| match e.kind() {
            io::ErrorKind::Interrupted => format!("Write aborted. {} partially written.", drive_name(disk, &dev)),
            _ => with_state(fail(disk, &e), format!("{} partially written.", drive_name(disk, &dev))),
        });
    }
    let writes = disk.layouts().iter().any(|own| own.kind == current.kind);
    let formatted = readable && writes && current.tracks().len() >= l.tracks().len();
    let Some(m) = medium(l).filter(|_| !formatted && disk.supports(DRIVE_COMMAND)) else {
        check_protected(disk)?;
        return set_layout(disk, l).map_err(|e| fail(disk, &e));
    };
    let header = m.header(l).and_then(|n| read(n, disk.sector_size()).ok()).unwrap_or_default();
    let v = m.for_copy(l, &header).expect("a drive with its own DOS formats a disk before a copy");
    // The drive's own format displays this itself.
    if disk.supports(FORMAT_TRACK) {
        volume::show_formatting(disk, &dev);
    }
    v.format(disk, l, &dev)
}

/// Formats each of the tracks `l` has after those of `own` that can't be read, for
/// them to be written. One that can't be formatted then fails to be written.
fn format_more_tracks(disk: &Disk, own: &Layout, l: &Layout) -> io::Result<()> {
    set_layout(disk, l)?;
    let id = disk.raw(|b| b.sector_id())?;
    for track in &l.tracks()[own.tracks().len()..] {
        stop::check()?;
        if read_track(disk, track)?.1.is_empty() {
            continue;
        }
        match disk.raw(|b| b.format_track(track, id)) {
            Err(e) if !matches!(Fault::of(&e), Some(Fault::Drive { .. })) => return Err(e),
            _ => {}
        }
    }
    Ok(())
}

/// The tracks of a disk that a copy or a test writes, with their places in the
/// layout. A track with the drive's own data isn't one.
fn tracks_to_write(l: &Layout) -> impl Iterator<Item = (usize, &Track)> {
    let first = medium(l).map_or(0, |m| m.first_track(l));
    l.tracks().iter().enumerate().filter(move |(_, t)| t.number >= first)
}

fn bytes_to_write(l: &Layout) -> u64 {
    tracks_to_write(l).map(|(_, t)| t.bytes() as u64).sum()
}

/// Writes `data` to every track. Returns false if any of it couldn't be
/// written.
fn write_tracks(disk: &Disk, l: &Layout, data: &[u8], skipped: &Skipped) -> Result<bool, String> {
    let name = floppy_name(disk);
    let mut progress = Progress::new(&name, bytes_to_write(l));
    let mut bad = Vec::new();
    let r = (|| -> io::Result<()> {
        let mut formatter = Formatter::new(disk, l)?;
        for (_, track) in tracks_to_write(l) {
            stop::check()?;
            let at = track.offset as usize;
            let chunk = &data[at..at + track.bytes()];
            let skip = skipped.on(track);
            bad.extend(formatter.write(track, chunk, &skip)?.map(|u| (track, u)));
            bad.extend(lost(skipped, track).map(|u| (track, u)));
            progress.add(chunk.len());
        }
        Ok(())
    })();
    progress.end();
    if let Err(e) = r {
        return Err(match e.kind() {
            io::ErrorKind::Interrupted => format!("Write aborted. {} partially written.", drive_name(disk, &name)),
            _ => with_state(fail(disk, &e), format!("{} partially written.", drive_name(disk, &name))),
        });
    }
    Ok(report_unwritten(&name, l, &bad))
}

/// The sectors with data that a copy leaves out of a track.
fn lost(skipped: &Skipped, track: &Track) -> Option<Unwritten> {
    Some(skipped.lost_on(track)).filter(|s| !s.is_empty()).map(Unwritten::Sectors)
}

/// Lists what couldn't be written, against `name`: tracks for a drive that
/// writes a track at once, otherwise sectors. Returns true when there is
/// nothing.
fn report_unwritten(name: &str, l: &Layout, bad: &[(&Track, Unwritten)]) -> bool {
    if bad.is_empty() {
        return true;
    }
    if bad.iter().all(|(_, u)| *u == Unwritten::Track) {
        let tracks = l.tracks().len();
        println!("{name}: {} of {tracks} tracks written", tracks - bad.len());
        let list: Vec<String> = bad.iter().map(|(t, _)| t.name()).collect();
        println!("Bad tracks: {}", list.join(", "));
        return false;
    }
    let sectors: Vec<(&Track, u32)> = bad
        .iter()
        .flat_map(|(t, u)| {
            let sectors = match u {
                Unwritten::Track => (0..t.sectors).collect(),
                Unwritten::Sectors(s) => s.clone(),
            };
            sectors.into_iter().map(|s| (*t, s))
        })
        .collect();
    println!("{name}: {} of {} sectors written", l.sectors() - sectors.len() as u64, l.sectors());
    println!("Bad sectors: {}", sector_list(&sectors));
    false
}

/// The sector that identifies a disk with layout `l`.
fn header_of(disk: &Disk, l: &Layout) -> Option<io::Result<Vec<u8>>> {
    medium(l)?.read_header(disk, l)
}

/// Waits for the disk in the drive to be changed. `wait` returns when the user
/// has done so, and is called again until the drive reports a new disk. For a
/// drive that doesn't detect a change, a new disk is one whose header sector
/// isn't `header`.
fn swap(disk: &Disk, l: &Layout, header: Option<&[u8]>, mut wait: impl FnMut() -> Result<(), String>) -> Result<(), String> {
    let name = floppy_name(disk);
    let same = if header.is_some() { "this disk has the same name and ID as the source" } else { "disk not changed" };
    let mut changed = false;
    loop {
        wait()?;
        let media = disk.media().map_err(|e| fail(disk, &e))?;
        changed |= disk.take_changed();
        if let Some(old) = header {
            // The cache has the old disk's sectors.
            disk.forget();
            // A disk that can't be read, or has another layout, is another disk.
            changed = media.unreadable.is_some()
                || header_of(disk, l).is_none_or(|new| new.map_or(true, |new| new != old));
        }
        if !media.present {
            println!("{name}: no disk");
        } else if !changed {
            println!("{name}: {same}");
        } else {
            return Ok(());
        }
    }
}

/// Copies every sector of the floppy in `from` to another floppy. `to` is the
/// destination drive, or None to copy in one drive, where `wait` is called for
/// the disks to be swapped. Returns false if any sector couldn't be read or
/// written. Unreadable sectors are zeros in the copy.
pub fn copy(
    from: &Arc<Disk>,
    to: Option<&Arc<Disk>>,
    yes: bool,
    wait: impl FnMut() -> Result<(), String>,
) -> Result<bool, String> {
    let own = layout_of(from)?;
    // The layout of the disk in `d`, whose drive can write this one's.
    let current = |d: &Disk| -> Result<Layout, String> {
        let current = layout_of(d)?;
        if !d.layouts().iter().any(|other| other.kind == own.kind) {
            let name = floppy_name(d);
            let has_model = d.raw(|b| Ok(b.model().is_some())).map_err(|e| fail(d, &e))?;
            let writes_it = |m: &drive::Model| m.layouts().iter().any(|l| l.kind == own.kind);
            // Other drives read and write it too.
            let compatible = drive::DRIVES.iter().filter(|m| writes_it(m)).count() > 1;
            // A drive without a name can't be identified, so the image file is offered.
            let image = image::for_layout(&own).next().map(|f| f.extension);
            let commodore = cbm::for_layout(&own).is_some();
            return Err(match own.kind {
                kind if !has_model && commodore && let Some(image) = image => {
                    let drive = if compatible { format!("{kind}-compatible") } else { kind.to_string() };
                    format!("{name}: {drive} drive or .{image} image required")
                }
                kind if !has_model => format!("{name}: {kind} disk required"),
                kind if compatible => format!("{name}: {kind}-compatible drive required"),
                kind if cbm::is_two_sided(&own) => {
                    let source = in_sentence(from, &floppy_name(from));
                    format!("{name}: {kind} drive required. The disk in {source} is double-sided")
                }
                kind => format!("{name}: {kind} drive required"),
            });
        }
        Ok(current)
    };
    // None is a copy the user declined. Otherwise whether the drive can read the
    // disk.
    let overwrite = |d: &Arc<Disk>| -> Result<Option<bool>, String> {
        let readable = check_writable(d)?;
        if yes || files::ask(&format!("Overwrite {}?", describe(d, readable)))? {
            return Ok(Some(readable));
        }
        println!("Cancelled.");
        Ok(None)
    };
    check_readable(from)?;
    let read_failed = |e: io::Error| match e.kind() {
        io::ErrorKind::Interrupted => "Read aborted.".to_string(),
        _ => fail(from, &e),
    };
    // With two drives, every check and question comes before the source is
    // copied.
    if let Some(to) = to {
        let was = current(to)?;
        let l = with_forty_tracks(from, own.clone()).map_err(read_failed)?;
        let tracks = l.tracks().len();
        if tracks > own.tracks().len() && forty_tracks(to).map_err(|e| fail(to, &e))?.is_none() {
            let (name, source) = (floppy_name(to), in_sentence(from, &floppy_name(from)));
            return Err(format!(
                "{name}: maximum {} tracks in this drive. The disk in {source} has {tracks}",
                own.tracks().len()
            ));
        }
        let Some(readable) = overwrite(to)? else {
            return Ok(true);
        };
        prepare(to, &was, readable, &l, |n, size| from.read(n * size as u64, size))?;
        return copy_tracks(from, to, &l);
    }

    current(from)?;
    let name = floppy_name(from);
    let l = with_forty_tracks(from, own.clone()).map_err(read_failed)?;
    let mut progress = Progress::new(&name, l.bytes());
    let mut data = Vec::with_capacity(l.bytes() as usize);
    let mut bad = Vec::new();
    let unwritten = may_be_unwritten(from, &l);
    let r = (|| -> io::Result<()> {
        for track in l.tracks() {
            stop::check()?;
            let (chunk, b) = read_track_without(from, track, &[], &unwritten)?;
            bad.extend(b.iter().map(|u| (track, u.sector)));
            data.extend_from_slice(&chunk);
            progress.add(chunk.len());
        }
        Ok(())
    })();
    progress.end();
    r.map_err(read_failed)?;
    let all_read = report_bad_sectors(&name, &l, &bad);

    let header = |n: u64, size: usize| data[n as usize * size..(n as usize + 1) * size].to_vec();
    // A Commodore drive doesn't report that its disk has changed.
    let old = medium(&l).and_then(|m| m.header(&l)).map(|n| header(n, from.sector_size()));
    swap(from, &l, old.as_deref(), wait)?;
    let was = current(from)?;
    let Some(readable) = overwrite(from)? else {
        return Ok(true);
    };
    prepare(from, &was, readable, &l, |n, size| Ok(header(n, size)))?;
    let all_written = write_tracks(from, &l, &data, &Skipped::default())?;
    Ok(all_read && all_written)
}

/// Copies every track of `from` to the disk in another drive. The Disk Manager
/// ROM copies a track itself where it can, so its data don't cross USB.
fn copy_tracks(from: &Arc<Disk>, to: &Arc<Disk>, l: &Layout) -> Result<bool, String> {
    let (source, name) = (floppy_name(from), floppy_name(to));
    let skipped = hard_disk::skipped(to, from, l).map_err(|e| fail(to, &e))?;
    let unused = hard_disk::unused(from, l);
    let may_be = may_be_unwritten(from, l);
    let drive = if from.supports(COPY_TRACK) && to.supports(COPY_TRACK) { to.drive() } else { None };
    let mut progress = Progress::new(&source, bytes_to_write(l));
    let mut unread = Vec::new();
    let mut unwritten = Vec::new();
    let r = (|| -> Result<(), String> {
        let stopped = |d: &Disk, e: io::Error| match e.kind() {
            io::ErrorKind::Interrupted => format!("Copy aborted. {} partially written.", drive_name(to, &name)),
            _ => with_state(fail(d, &about_both(e, &source, &name)), format!("{} partially written.", drive_name(to, &name))),
        };
        let mut formatter = Formatter::new(to, l).map_err(|e| stopped(to, e))?;
        for (_, track) in tracks_to_write(l) {
            stop::check().map_err(|e| stopped(from, e))?;
            let (skip, not_read) = (skipped.on(track), unused.on(track));
            let copied = match &drive {
                // A drive with its own DOS makes all its tries for COPY_TRACK.
                Some(d)
                    if skip.is_empty()
                        && not_read.is_empty()
                        && !(from.supports(DRIVE_COMMAND) && may_be.iter().any(|p| p.0 == track.number)) =>
                {
                    formatter.before(track).map_err(|e| stopped(to, e))?;
                    let copy = || copy_track(from, to, track, d).map_err(|(d, e)| stopped(d, e));
                    let copied = match copy()? {
                        Some((_, Some(_))) if formatter.after(track).map_err(|e| stopped(to, e))? => copy()?,
                        copied => copied,
                    };
                    // The response doesn't have a sector's error, which READ's has.
                    copied.filter(|(b, _)| b.is_empty() || may_be.is_empty())
                }
                _ => None,
            };
            match copied {
                Some((b, u)) => {
                    unread.extend(b.into_iter().map(|s| (track, s)));
                    unwritten.extend(u.map(|u| (track, u)));
                }
                None => {
                    let (data, b) = read_track_without(from, track, &not_read, &may_be).map_err(|e| stopped(from, e))?;
                    unread.extend(b.into_iter().map(|u| (track, u.sector)));
                    let u = formatter.write(track, &data, &skip).map_err(|e| stopped(to, e))?;
                    unwritten.extend(u.map(|u| (track, u)));
                }
            }
            unwritten.extend(lost(&skipped, track).map(|u| (track, u)));
            progress.add(track.bytes());
        }
        hard_disk::finish(to, from, l, &skipped).map_err(|e| stopped(to, e))
    })();
    progress.end();
    r?;
    let all_read = report_bad_sectors(&source, l, &unread);
    let all_written = report_unwritten(&name, l, &unwritten);
    Ok(all_read && all_written)
}

/// `e`, for a copy from the drive `source` to `name`. One that has stopped answering
/// can be either.
fn about_both(e: io::Error, source: &str, name: &str) -> io::Error {
    match Fault::of(&e) {
        Some(Fault::Hung { drive, elapsed_ms, off, .. }) => {
            let other = if drive == source { name } else { source };
            Fault::Hung { drive, elapsed_ms, off, other: Some(other.to_string()) }.error()
        }
        _ => e,
    }
}

/// The sectors COPY_TRACK couldn't read and what it couldn't write.
type TrackCopy = (Vec<u32>, Option<Unwritten>);

/// Has the Disk Manager ROM copy a track. Returns None when the drive copied
/// from failed, for the track to be copied a sector at a time. An error has the
/// disk it is about.
fn copy_track<'a>(
    from: &'a Disk,
    to: &'a Disk,
    track: &Track,
    drive: &Drive,
) -> Result<Option<TrackCopy>, (&'a Disk, io::Error)> {
    let first = track.first_sector as u32;
    let on_track = |s: Vec<u32>| s.into_iter().map(|s| s - first).collect::<Vec<_>>();
    let send = || from.raw(|b| Ok(b.copy_track(track, drive))).map_err(|e| (from, e));
    let mut r = send()?;
    if let Err(e) = &r
        && e.destination
        && dos_mismatch(&e.error)
    {
        match to.raw(|b| b.accept_version()) {
            Ok(()) => r = send()?,
            // A drive whose memory addresses the client doesn't have. The error
            // is its own.
            Err(unsupported) if unsupported.kind() == io::ErrorKind::Unsupported => {
                let Some(Fault::Drive { message, .. }) = Fault::of(&e.error) else { unreachable!("dos_mismatch has a message") };
                return Err((to, io::Error::other(message)));
            }
            Err(e) => return Err((to, e)),
        }
    }
    match r {
        Ok(Copied { unreadable, unwritten }) => {
            let unwritten = (!unwritten.is_empty()).then(|| Unwritten::Sectors(on_track(unwritten)));
            Ok(Some((on_track(unreadable), unwritten)))
        }
        Err(e) if matches!(Fault::of(&e.error), Some(Fault::Drive { .. })) => {
            // The source's unreadable sectors aren't known.
            Ok(e.destination.then(|| (Vec::new(), Some(Unwritten::Track))))
        }
        Err(e) => Err((if e.destination { to } else { from }, e.error)),
    }
}

/// The test pattern for a track in a pass, with the track counted from 0 of
/// `tracks`. Passes go in pairs: a pseudo-random pattern, different for every
/// track and every pair, then its inverse.
fn pattern(track: usize, tracks: usize, pass: u32) -> Pattern {
    // An odd multiplier maps every non-zero value below 2^32 to a non-zero
    // one, and SEED must not be 0.
    let n = (pass / 2) * tracks as u32 + track as u32 + 1;
    Pattern {
        seed: n.wrapping_mul(0x9E37_79B1),
        mask: if pass % 2 == 1 { 0xFFFF_FFFF } else { 0 },
    }
}

/// One line redrawn on the terminal.
pub struct Status {
    tty: bool,
    width: usize,
}

impl Status {
    /// A status line that displays only when the output is a terminal.
    pub fn new() -> Status {
        Status {
            tty: io::stdout().is_terminal(),
            width: 0,
        }
    }

    pub fn show(&mut self, line: String) {
        if !self.tty {
            return;
        }
        let pad = self.width.saturating_sub(line.len());
        print!("\r{line}{}", " ".repeat(pad));
        let _ = io::stdout().flush();
        self.width = line.len();
    }

    pub fn end(&mut self) {
        if self.tty && self.width > 0 {
            println!();
        }
    }
}

/// Erases the floppy and tests every track in `passes` passes. If it passes,
/// writes an empty volume. Returns false if it fails.
pub fn test_floppy(disk: &Arc<Disk>, passes: u32, options: Options, yes: bool) -> Result<bool, String> {
    let l = layout_to_format(disk, options.single_sided)?;
    let v = Volume::new(&l, options)?;
    let readable = check_writable(disk)?;
    if !yes && !files::ask(&format!("Erase and test {}?", describe(disk, readable)))? {
        println!("Cancelled.");
        return Ok(true);
    }
    let dev = floppy_name(disk);
    let partial = |why: String| with_state(why, format!("Test failed. {}", erased(disk, &dev)));
    // A drive with its own DOS writes sectors only to a formatted disk.
    let stopped = |e: io::Error| match e.kind() {
        io::ErrorKind::Interrupted => format!("Test aborted. {}", erased(disk, &dev)),
        _ => partial(fail(disk, &e)),
    };
    // From before the format, which adds the blocks that fail in it to the list.
    let listed = if readable { hard_disk::listed(disk, &l) } else { None };
    let mut found = Findings::new();
    let bad = v.before_test(disk, &l, &dev).map_err(|why| match why {
        NotFormatted::Unchanged(why) => why,
        NotFormatted::Partial(why) => partial(why),
        NotFormatted::Stopped(e) => stopped(e),
    })?;
    for &n in &bad {
        add(&mut found, (n, FORMAT), 0, Some("format failed".into()));
    }
    let passes = if v.can_test(&l, &bad) { passes } else { 0 };
    let mut status = Status::new();
    let listed = listed.or_else(|| hard_disk::listed(disk, &l)).unwrap_or_default();
    let t = test_tracks(disk, &l, passes, found, &listed, &mut status);
    status.end();
    t.result.map_err(stopped)?;
    for line in report(&dev, &l, &t.found) {
        println!("{line}");
    }
    if failed(&t.found) {
        return Ok(false);
    }
    v.write_after_test(disk, &l)?;
    formatted(&in_sentence(disk, &dev), &v);
    Ok(true)
}

/// Displays that a disk has a new volume.
pub fn formatted(dev: &str, v: &Volume) {
    println!("Formatted {dev}");
    println!("  Volume: {}", v.name);
}

/// The result of a pass on a track.
#[derive(Default)]
struct Found {
    /// The first failure of the pass.
    failure: Option<String>,
    /// Neither displayed nor counted for a pass with a failure.
    retries: u32,
}

/// Keyed by track, counted from 0 in the layout, then pass counted from 1.
type Findings = BTreeMap<(usize, u32), Found>;

/// The pass of a track that couldn't be formatted, which is in no other pass.
const FORMAT: u32 = 0;

struct Tested {
    /// Each track and pass with a retry or a failure.
    found: Findings,
    result: io::Result<()>,
}

fn failed(found: &Findings) -> bool {
    found.values().any(|f| f.failure.is_some())
}

fn retries(found: &Findings) -> u32 {
    found.values().filter(|f| f.failure.is_none()).map(|f| f.retries).sum()
}

fn retry_count(n: u32) -> String {
    format!("{n} {}", if n == 1 { "retry" } else { "retries" })
}

/// The result of a test: whether the disk passed, then a line for each track
/// and pass with a failure or a retry.
fn report(dev: &str, l: &Layout, found: &Findings) -> Vec<String> {
    let verdict = if failed(found) { "failed" } else { "passed" };
    let mut lines = vec![match retries(found) {
        0 => format!("{dev}: {verdict}"),
        n => format!("{dev}: {verdict}, {}", retry_count(n)),
    }];
    for (&(track, pass), f) in found {
        let what = f.failure.clone().unwrap_or_else(|| retry_count(f.retries));
        let pass = if pass == FORMAT { String::new() } else { format!(" (pass {pass})") };
        lines.push(format!("Track {}: {what}{pass}", l.tracks()[track].name()));
    }
    lines
}

/// Each pass writes a test pattern to every track, then has the Disk Manager ROM
/// verify every track. Only the requests and the results cross the link. `found` has
/// the tracks that couldn't be formatted, which are left out. `listed` has the bad
/// blocks in the drive's own list, which aren't failures.
fn test_tracks(disk: &Disk, l: &Layout, passes: u32, found: Findings, listed: &Skipped, status: &mut Status) -> Tested {
    let name = floppy_name(disk);
    let tracks = l.tracks();
    let formatted: Vec<(usize, &Track)> = tracks_to_write(l).filter(|(n, _)| !found.contains_key(&(*n, FORMAT))).collect();
    let mut t = Tested { found, result: Ok(()) };
    t.result = (|| -> io::Result<()> {
        for pass in 0..passes {
            let shown = pass + 1;
            let progress = |found: &Findings, doing: &str, track: &Track| {
                let line = format!("{name}: pass {shown} of {passes}, {doing} track {}", track.name());
                match retries(found) {
                    0 => line,
                    n => format!("{line}, {}", retry_count(n)),
                }
            };
            for &(n, track) in &formatted {
                stop::check()?;
                status.show(progress(&t.found, "writing", track));
                match disk.raw(|b| b.write_pattern(track, pattern(n, tracks.len(), pass))) {
                    Ok(w) => {
                        let unwritten = not_listed(&w.unwritten, track, listed);
                        let what = (!unwritten.is_empty()).then(|| format!("{} write failed", sectors(&unwritten)));
                        add(&mut t.found, (n, shown), if unwritten == w.unwritten { w.retries } else { 0 }, what);
                    }
                    Err(e) => match Fault::of(&e) {
                        Some(Fault::Drive { .. }) => add(&mut t.found, (n, shown), 0, Some("write failed".into())),
                        _ => return Err(e),
                    },
                }
            }
            for &(n, track) in &formatted {
                stop::check()?;
                status.show(progress(&t.found, "verifying", track));
                let v = match disk.raw(|b| b.verify_pattern(track, pattern(n, tracks.len(), pass))) {
                    Ok(v) => v,
                    Err(e) => match Fault::of(&e) {
                        Some(fault @ Fault::Drive { .. }) => {
                            add(&mut t.found, (n, shown), 0, Some(fault.on_track()));
                            continue;
                        }
                        _ => return Err(e),
                    },
                };
                let (unreadable, differs) = (not_listed(&v.unreadable, track, listed), not_listed(&v.differs, track, listed));
                let all = (&unreadable, &differs) == (&v.unreadable, &v.differs);
                add(&mut t.found, (n, shown), if all { v.retries } else { 0 }, not_verified(&unreadable, &differs));
            }
        }
        Ok(())
    })();
    t
}

/// The failed sectors that aren't bad blocks in the drive's list. `failed` has the
/// numbers they have on the disk. The retries of a track with one that is aren't known.
fn not_listed(failed: &[u32], track: &Track, listed: &Skipped) -> Vec<u32> {
    let known = listed.on(track);
    failed.iter().copied().filter(|s| !known.contains(&(s - track.first_sector as u32))).collect()
}

/// Adds a command's result for a track. Only the first failure of a pass is
/// kept.
fn add(found: &mut Findings, at: (usize, u32), retries: u32, failure: Option<String>) {
    if retries == 0 && failure.is_none() {
        return;
    }
    let f = found.entry(at).or_default();
    f.retries += retries;
    if f.failure.is_none() {
        f.failure = failure;
    }
}

/// `sector 3` or `sectors 3, 4`.
fn sectors(s: &[u32]) -> String {
    let list: Vec<String> = s.iter().map(u32::to_string).collect();
    let word = if s.len() == 1 { "sector" } else { "sectors" };
    format!("{word} {}", list.join(", "))
}

/// Displays what will be written to `target` and prompts for confirmation unless
/// `yes` is set. Returns false if the user declined.
pub fn confirm_format(target: &str, v: &Volume, quick: bool, yes: bool) -> Result<bool, String> {
    println!("Format {target}");
    println!("  Volume: {}", v.name);
    // A quick format keeps the disk's ID.
    if let Some(id) = v.id().filter(|_| !quick) {
        println!("  ID: {}", String::from_utf8_lossy(&id));
    }
    println!("  Filesystem: {}", v.filesystem());
    if !yes && !files::confirm()? {
        println!("Cancelled.");
        return Ok(false);
    }
    Ok(true)
}

/// Creates an image file of an empty disk with layout `l`.
pub fn create_image(file: &Path, l: &Layout, options: Options, yes: bool) -> Result<bool, String> {
    if options.single_sided {
        return Err(drive::single_sided_required());
    }
    let v = Volume::new(l, options)?;
    let dev = file.display().to_string();
    if !confirm_format(&dev, &v, false, yes)? {
        return Ok(false);
    }
    let failed = |e: io::Error| format!("{dev}: {}", crate::text::os(&e));
    std::fs::File::create_new(file).and_then(|f| f.set_len(l.bytes())).map_err(failed)?;
    let disk = Disk::new(Box::new(FileBackend::open(file)?));
    v.format(&disk, l, &dev)?;
    formatted(&dev, &v);
    Ok(true)
}

/// Writes an empty volume to a disk of blocks, or an image of one.
pub fn format_blocks(
    disk: &Arc<Disk>,
    v: &Volume,
    yes: bool,
    write: impl FnOnce() -> Result<(), String>,
) -> Result<bool, String> {
    let name = disk.source().to_string();
    let readable = check_writable(disk)?;
    if !confirm_format(&to_format(disk, name.clone(), readable), v, false, yes)? {
        return Ok(false);
    }
    write().map_err(|why| with_state(why, format!("Format failed. {name} may be partially erased.")))?;
    formatted(&name, v);
    Ok(true)
}

/// Formats a floppy or an image of one and writes an empty volume. `quick`
/// writes the volume to a disk that is already formatted and leaves the rest of
/// it as it is. `image` is the image file's path, when it is one.
pub fn format(
    disk: &Arc<Disk>,
    image: Option<&Path>,
    options: Options,
    quick: bool,
    yes: bool,
) -> Result<bool, String> {
    let l = if quick { layout_of(disk)? } else { layout_to_format(disk, options.single_sided)? };
    let v = Volume::new(&l, options)?;
    let dev = image.map_or_else(|| floppy_name(disk), |p| p.display().to_string());
    let readable = check_writable(disk)?;
    if !confirm_format(&to_format(disk, in_sentence(disk, &dev), readable), &v, quick, yes)? {
        return Ok(false);
    }
    if quick {
        check_protected(disk)?;
        let state = format!("Format failed. {} may be partially erased.", drive_name(disk, &dev));
        v.write(disk, &l).map_err(|why| with_state(why, state))?;
    } else {
        v.format(disk, &l, &dev)?;
    }
    formatted(&in_sentence(disk, &dev), &v);
    Ok(true)
}

#[cfg(all(test, unix))]
mod cbm_tests;

#[cfg(all(test, unix))]
pub mod tests {
    use super::*;
    use crate::files::Session;
    use crate::fs::DateStamp;
    use crate::fs::ffs;
    use crate::fs::ffs::tests::{bytes, check};
    use crate::layout::amiga::{self, SECTOR_SIZE as SS};
    use crate::fs::ffs::volume::{DOS0, empty_volume};
    use crate::files::FileCommand;
    use crate::pipe::PipeBackend;
    use crate::sim::{self, Action, Amiga, Config, Floppies, Floppy};
    use clap::Parser;
    use std::fs::{File, OpenOptions};
    use std::path::PathBuf;
    use std::thread;

    const ADF: usize = 1760 * SS;

    #[derive(Parser)]
    #[command(no_binary_name = true)]
    struct Line {
        #[command(subcommand)]
        command: FileCommand,
    }

    fn run(s: &mut Session, line: &str) -> Result<(), String> {
        let words: Vec<&str> = line.split(' ').collect();
        s.run(&Line::try_parse_from(words).unwrap().command)
    }

    fn file(name: &str, data: &[u8]) -> PathBuf {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(name);
        std::fs::write(&path, data).unwrap();
        path
    }

    fn open(path: &PathBuf) -> File {
        OpenOptions::new().read(true).write(true).open(path).unwrap()
    }

    fn options(name: &str, fs: Fs) -> Options<'_> {
        Options {
            name: Some(name),
            fs: Some(fs),
            id: None,
            single_sided: false,
        }
    }

    /// An ADF with an empty volume called `label`.
    fn volume(name: &str, label: &str, dos_type: u32) -> PathBuf {
        file(name, &empty_volume(1760, dos_type, label.as_bytes(), DateStamp::now()))
    }

    /// Starts the simulator with `adf` in DF0 and opens DF0.
    fn df0(adf: &PathBuf, setup: impl FnOnce(&mut Floppy)) -> (Arc<Disk>, Floppies) {
        df0_with(adf, setup, Config::default())
    }

    fn df0_with(adf: &PathBuf, setup: impl FnOnce(&mut Floppy), cfg: Config) -> (Arc<Disk>, Floppies) {
        let (sim_end, client_end) = sim::pair();
        let mut f = Floppy {
            disk: Some(open(adf)),
            ..Floppy::default()
        };
        setup(&mut f);
        let floppies: Floppies = Arc::default();
        floppies.lock().unwrap()[0] = Some(f);
        let cfg = Config {
            floppies: floppies.clone(),
            ..cfg
        };
        thread::spawn(move || Amiga::new(sim_end, cfg).run());
        let b = PipeBackend::start(Box::new(client_end), "df0").unwrap();
        (Arc::new(Disk::new(Box::new(b))), floppies)
    }

    /// The Amiga writes an entire track for any part of it, so a file's blocks on a track are in
    /// one request, wherever on the first track they start.
    #[test]
    fn a_file_is_written_a_track_at_a_time() {
        let pc = file("ami-put.bin", &bytes(60_000, 5));
        for dos_type in [ffs::OFS, ffs::FFS_INTL] {
            let adf = volume("ami-put.adf", "Files", ffs::volume::dos_type(dos_type));
            let tracks: Arc<std::sync::Mutex<Vec<(u16, u8)>>> = Arc::default();
            let log = tracks.clone();
            let cfg = Config {
                script: Some(Box::new(move |r| {
                    if r.message_type == crate::codes::WRITE {
                        log.lock().unwrap().push((u16::from_be_bytes([r.payload[8], r.payload[9]]), r.payload[10]));
                    }
                    vec![]
                })),
                ..Config::default()
            };
            let (disk, _) = df0_with(&adf, |_| {}, cfg);
            run(&mut Session::open(disk).unwrap(), &format!("put {} DF0:a", pc.display())).unwrap();
            assert_eq!(check(&adf)["a"], bytes(60_000, 5));
            let tracks = std::mem::take(&mut *tracks.lock().unwrap());
            // The root and the map are on this one, and the file starts on it.
            let own = (40, 0);
            let mut others: Vec<_> = tracks.iter().filter(|t| **t != own).collect();
            assert_eq!(others.len(), 11, "{tracks:?}");
            others.sort();
            others.dedup();
            assert_eq!(others.len() + tracks.iter().filter(|t| **t == own).count(), tracks.len(), "each once");
            assert_eq!(tracks.iter().filter(|t| **t == own).count(), 5, "flag, data, map, root, flag");
        }
    }

    /// The data the Disk Manager ROM writes for `pattern`, on a DD track.
    fn generated(p: Pattern) -> Vec<u8> {
        sim::random_pattern(p.seed, p.mask, 11 * SS)
    }

    fn sector(data: &[u8], n: u64) -> &[u8] {
        &data[n as usize * SS..(n as usize + 1) * SS]
    }

    /// Starts the simulator with `one` in DF0 and `two` in DF1 and opens both.
    fn two_drives(one: &PathBuf, two: &PathBuf) -> (Arc<Disk>, Arc<Disk>) {
        two_drives_with(one, two, |_| {})
    }

    fn two_drives_with(one: &PathBuf, two: &PathBuf, setup: impl FnOnce(&mut [Option<Floppy>; 4])) -> (Arc<Disk>, Arc<Disk>) {
        let (a, b, _) = two_drives_and(one, two, setup);
        (a, b)
    }

    fn two_drives_and(
        one: &PathBuf,
        two: &PathBuf,
        setup: impl FnOnce(&mut [Option<Floppy>; 4]),
    ) -> (Arc<Disk>, Arc<Disk>, Floppies) {
        let (sim_end, client_end) = sim::pair();
        let drive = |p: &PathBuf| {
            Some(Floppy {
                disk: Some(open(p)),
                ..Floppy::default()
            })
        };
        let floppies: Floppies = Arc::default();
        floppies.lock().unwrap()[0] = drive(one);
        floppies.lock().unwrap()[1] = drive(two);
        setup(&mut floppies.lock().unwrap());
        let cfg = Config {
            floppies: floppies.clone(),
            ..Config::default()
        };
        thread::spawn(move || Amiga::new(sim_end, cfg).run());
        let c = crate::pipe::Connection::on(Box::new(client_end));
        let disk = |b: PipeBackend| Arc::new(Disk::new(Box::new(b)));
        let a = c.drive("df0").unwrap();
        let b = c.drive("df1").unwrap();
        (disk(a), disk(b), floppies)
    }

    #[test]
    fn copies_between_two_drives() {
        let data = bytes(ADF, 11);
        let one = file("copy-one.adf", &data);
        let two = file("copy-two.adf", &vec![0; ADF]);
        let (a, b) = two_drives(&one, &two);
        let no_swap = || -> Result<(), String> { panic!("no swap with two drives") };
        assert!(copy(&a, Some(&b), true, no_swap).unwrap());
        assert_eq!(std::fs::read(&two).unwrap(), data);
    }

    /// Has the simulator count the requests by MESSAGE_TYPE.
    fn counted() -> (Config, Arc<std::sync::Mutex<BTreeMap<u8, usize>>>) {
        let counts: Arc<std::sync::Mutex<BTreeMap<u8, usize>>> = Arc::default();
        let log = counts.clone();
        let cfg = Config {
            script: Some(Box::new(move |r| {
                *log.lock().unwrap().entry(r.message_type).or_default() += 1;
                vec![]
            })),
            ..Config::default()
        };
        (cfg, counts)
    }

    /// Only the two tracks with the volume's blocks cross USB. The other
    /// tracks are blank.
    #[test]
    fn a_format_writes_blank_tracks() {
        let adf = file("fl-format.adf", &bytes(ADF, 13));
        let (cfg, counts) = counted();
        let (disk, _) = df0_with(&adf, |_| {}, cfg);
        assert!(format(&disk, None, options("Blank", ffs::FFS_INTL), false, true).unwrap());
        assert!(check(&adf).is_empty());
        let got = std::fs::read(&adf).unwrap();
        assert!(got[11 * SS..80 * 11 * SS].iter().all(|&b| b == 0));
        let counts = counts.lock().unwrap();
        assert_eq!((counts[&crate::codes::FORMAT_TRACK], counts[&crate::codes::WRITE]), (160, 2));
    }

    #[test]
    fn a_quick_format_keeps_the_other_tracks() {
        let old = bytes(ADF, 14);
        let adf = file("fl-quick.adf", &old);
        let (cfg, counts) = counted();
        let (disk, _) = df0_with(&adf, |_| {}, cfg);
        assert!(format(&disk, None, options("Quick", ffs::OFS), true, true).unwrap());
        assert!(check(&adf).is_empty());
        let got = std::fs::read(&adf).unwrap();
        assert_eq!(got[11 * SS..80 * 11 * SS], old[11 * SS..80 * 11 * SS]);
        assert!(!counts.lock().unwrap().contains_key(&crate::codes::FORMAT_TRACK));
    }

    /// Bad sectors of the source are zeros in the copy, and a bad track of the
    /// destination is left as it was.
    #[test]
    fn copies_past_bad_sectors_and_tracks() {
        let (src, old) = (bytes(ADF, 15), bytes(ADF, 16));
        let one = file("copy-bad-one.adf", &src);
        let two = file("copy-bad-two.adf", &old);
        let (a, b) = two_drives_with(&one, &two, |f| {
            f[0].as_mut().unwrap().bad_read = [135].into();
            f[1].as_mut().unwrap().bad_write = [40].into();
        });
        let no_swap = || -> Result<(), String> { panic!("no swap with two drives") };
        assert!(!copy(&a, Some(&b), true, no_swap).unwrap());
        let got = std::fs::read(&two).unwrap();
        for n in 0..1760 {
            let want = match n {
                135 => &[0; SS][..],
                440..=450 => sector(&old, n),
                _ => sector(&src, n),
            };
            assert_eq!(sector(&got, n), want, "sector {n}");
        }
    }

    /// When the drive copied from fails a COPY_TRACK, that track is copied with
    /// READ and WRITE, and a sector that can't be read is zeros.
    #[test]
    fn a_failed_copy_track_is_copied_with_read_and_write() {
        use crate::codes::{COPY_TRACK, DRIVE_TIMEOUT, READ, WRITE};
        let src = bytes(ADF, 21);
        let one = file("copy-fallback-one.adf", &src);
        let two = file("copy-fallback-two.adf", &bytes(ADF, 22));
        let (sim_end, client_end) = sim::pair();
        let drive = |p: &PathBuf, bad_read: &[u32]| {
            Some(Floppy {
                disk: Some(open(p)),
                bad_read: bad_read.iter().copied().collect(),
                ..Floppy::default()
            })
        };
        let floppies: Floppies = Arc::default();
        floppies.lock().unwrap()[0] = drive(&one, &[25]);
        floppies.lock().unwrap()[1] = drive(&two, &[]);
        let seen: Arc<std::sync::Mutex<Vec<u8>>> = Arc::default();
        let log = seen.clone();
        let cfg = Config {
            floppies,
            script: Some(Box::new(move |r| {
                let mut seen = log.lock().unwrap();
                seen.push(r.message_type);
                // Track 2, which has sector 25.
                let third = seen.iter().filter(|&&t| t == COPY_TRACK).count() == 3;
                if r.message_type == COPY_TRACK && third { vec![Action::Status(DRIVE_TIMEOUT)] } else { vec![] }
            })),
            ..Config::default()
        };
        thread::spawn(move || Amiga::new(sim_end, cfg).run());
        let c = crate::pipe::Connection::on(Box::new(client_end));
        let disk = |name| Arc::new(Disk::new(Box::new(c.drive(name).unwrap())));
        let (a, b) = (disk("df0"), disk("df1"));
        let no_swap = || -> Result<(), String> { panic!("no swap with two drives") };
        assert!(!copy(&a, Some(&b), true, no_swap).unwrap());
        let got = std::fs::read(&two).unwrap();
        for n in 0..1760 {
            let want = if n == 25 { &[0; SS][..] } else { sector(&src, n) };
            assert_eq!(sector(&got, n), want, "sector {n}");
        }
        let count = |t: u8| seen.lock().unwrap().iter().filter(|&&s| s == t).count();
        // The track fails at sector 25, then the sectors before and after it are
        // read.
        assert_eq!((count(COPY_TRACK), count(READ), count(WRITE)), (160, 3, 1));
    }

    #[test]
    fn a_copy_reports_the_drive_that_failed() {
        let one = file("copy-gone-one.adf", &bytes(ADF, 17));
        let two = file("copy-gone-two.adf", &bytes(ADF, 18));
        let (a, b) = two_drives_with(&one, &two, |f| f[1].as_mut().unwrap().write_protected = true);
        let l = layout_of(&a).unwrap();
        assert_eq!(copy_tracks(&a, &b, &l).unwrap_err(), "DF1: write-protected\nDF1 partially written.");
    }

    /// No disk in the destination comes before a changed disk in the source,
    /// whose change is then still reported.
    #[test]
    fn a_copy_checks_each_status_for_both_drives() {
        let one = file("copy-order-one.adf", &bytes(ADF, 19));
        let two = file("copy-order-two.adf", &bytes(ADF, 20));
        let (a, b, floppies) = two_drives_and(&one, &two, |_| {});
        let l = layout_of(&a).unwrap();
        {
            let mut f = floppies.lock().unwrap();
            f[0].as_mut().unwrap().insert(Some(open(&one)));
            f[1].as_mut().unwrap().insert(None);
        }
        assert_eq!(copy_tracks(&a, &b, &l).unwrap_err(), "DF1: no disk\nDF1 partially written.");
        let e = a.read(0, SS).unwrap_err();
        assert_eq!(Fault::of(&e), Some(Fault::MediaChanged));
    }

    #[test]
    fn copy_requires_disks_of_one_kind() {
        let dd = file("kind-dd.adf", &vec![0; ADF]);
        let hd = file("kind-hd.adf", &vec![0; 2 * ADF]);
        let (a, b) = two_drives(&hd, &dd);
        let no_swap = || -> Result<(), String> { panic!("no swap with two drives") };
        assert_eq!(copy(&a, Some(&b), true, no_swap).unwrap_err(), "DF1: HD disk required");
        assert_eq!(copy(&b, Some(&a), true, no_swap).unwrap_err(), "DF0: DD disk required");
    }

    #[test]
    fn copies_in_one_drive() {
        let data = bytes(ADF, 12);
        let one = file("swap-one.adf", &data);
        let two = file("swap-two.adf", &vec![0; ADF]);
        let (disk, floppies) = df0(&one, |_| {});
        let insert = |p: Option<&PathBuf>| {
            floppies.lock().unwrap()[0].as_mut().unwrap().insert(p.map(open))
        };
        // The wait is repeated until a different disk is in the drive.
        let mut calls = 0;
        let ok = copy(&disk, None, true, || {
            calls += 1;
            match calls {
                1 => {}
                2 => insert(None),
                _ => insert(Some(&two)),
            }
            Ok(())
        });
        assert!(ok.unwrap());
        assert_eq!(calls, 3);
        assert_eq!(std::fs::read(&two).unwrap(), data);
        assert_eq!(std::fs::read(&one).unwrap(), data);
    }

    #[test]
    fn reads_an_adf_with_bad_sectors() {
        let src = bytes(ADF, 1);
        let adf = file("fl-read-src.adf", &src);
        let (disk, _) = df0(&adf, |f| f.bad_read = [135, 136, 1759].into());
        let out = file("fl-read-out.adf", b"");
        assert!(!read_disk(&disk, &out, true).unwrap());
        let got = std::fs::read(&out).unwrap();
        assert_eq!(got.len(), ADF);
        for n in 0..1760 {
            if [135, 136, 1759].contains(&n) {
                assert!(sector(&got, n).iter().all(|&b| b == 0), "sector {n}");
            } else {
                assert_eq!(sector(&got, n), sector(&src, n), "sector {n}");
            }
        }
    }

    #[test]
    fn a_drive_failure_identifies_the_track() {
        let adf = file("fl-fail.adf", &bytes(ADF, 9));
        let (disk, _) = df0(&adf, |f| {
            f.bad_read = [135].into();
            f.bad_write = [40].into();
        });
        let mut buf = vec![0u8; 11 * SS];
        for (lba, n) in [(132, 11), (134, 2)] {
            let e = disk.raw(|b| b.read(lba, &mut buf[..n * SS])).unwrap_err().to_string();
            assert!(e.starts_with("DF0: track 6 side 0: sector 3 unreadable after "), "{e}");
        }
        let e = disk.raw(|b| b.write(440, &buf)).unwrap_err().to_string();
        assert!(e.starts_with("DF0: track 20 side 0: write failed after "), "{e}");
    }

    #[test]
    fn a_failed_format_says_so() {
        let adf = file("fl-format-fail.adf", &bytes(ADF, 11));
        let (disk, _) = df0(&adf, |f| f.bad_write = [40].into());
        let e = format(&disk, None, options("Blank", ffs::FFS_INTL), false, true).unwrap_err();
        assert!(e.starts_with("DF0: track 20 side 0: write failed after "), "{e}");
        assert!(e.ends_with("\nFormat failed. DF0 partially erased."), "{e}");
    }

    #[test]
    fn a_stopped_test_says_so() {
        let adf = file("fl-test-stopped.adf", &bytes(ADF, 12));
        let mut writes = 0;
        let cfg = Config {
            script: Some(Box::new(move |r| {
                if r.message_type == crate::codes::WRITE_TEST_PATTERN {
                    writes += 1;
                    if writes == 3 {
                        return vec![Action::Status(crate::codes::BAD_REQUEST)];
                    }
                }
                vec![]
            })),
            ..Config::default()
        };
        let (disk, _) = df0_with(&adf, |_| {}, cfg);
        let e = test_floppy(&disk, 1, options("Blank", ffs::FFS_INTL), true).unwrap_err();
        assert!(e.ends_with("\nTest failed. DF0 partially erased."), "{e}");
    }

    #[test]
    fn a_verify_timeout_marks_the_track() {
        let adf = file("fl-verify-timeout.adf", &bytes(ADF, 10));
        let mut verifies = 0;
        let cfg = Config {
            script: Some(Box::new(move |r| {
                if r.message_type == crate::codes::VERIFY_TEST_PATTERN {
                    verifies += 1;
                    if verifies == 6 {
                        return vec![Action::Status(crate::codes::DRIVE_TIMEOUT)];
                    }
                }
                vec![]
            })),
            ..Config::default()
        };
        let (disk, _) = df0_with(&adf, |_| {}, cfg);
        let l = layout_of(&disk).unwrap();
        let t = test_tracks(&disk, &l, 1, Findings::new(), &Skipped::default(), &mut Status { tty: false, width: 0 });
        t.result.unwrap();
        assert_eq!(report("DF0", &amiga::dd(), &t.found), ["DF0: failed", "Track 2 side 1: drive timeout after 0 ms (pass 1)"]);
    }

    #[test]
    fn questions_identify_the_volume() {
        let one = volume("fl-describe.adf", "One", crate::fs::ffs::empty::DOS3);
        let (disk, _) = df0(&one, |_| {});
        assert_eq!(describe(&disk, true), "DF0 (Volume: One)");
    }

    #[test]
    fn reads_a_good_disk_exactly() {
        let src = bytes(ADF, 2);
        let adf = file("fl-good-src.adf", &src);
        let (disk, _) = df0(&adf, |_| {});
        let out = file("fl-good-out.adf", b"");
        assert!(read_disk(&disk, &out, true).unwrap());
        assert_eq!(std::fs::read(&out).unwrap(), src);
    }

    #[test]
    fn reads_and_writes_an_hd_disk() {
        let src = bytes(2 * ADF, 5);
        let new = bytes(2 * ADF, 6);
        let disk_file = file("fl-hd-disk.adf", &src);
        let adf = file("fl-hd-new.adf", &new);
        let (disk, _) = df0(&disk_file, |f| f.bad_write = [12].into());
        let out = file("fl-hd-out.adf", b"");
        assert!(read_disk(&disk, &out, true).unwrap());
        assert_eq!(std::fs::read(&out).unwrap(), src);
        // A track of an HD disk is 22 sectors, so the bad track 12 is
        // sectors 264 to 285.
        assert!(!write_disk(&disk, &adf, true, false).unwrap());
        let got = std::fs::read(&disk_file).unwrap();
        let track = 22 * SS;
        assert_eq!(got[..12 * track], new[..12 * track]);
        assert_eq!(got[12 * track..13 * track], src[12 * track..13 * track]);
        assert_eq!(got[13 * track..], new[13 * track..]);
    }

    #[test]
    fn writes_an_adf_past_a_bad_track() {
        let old = bytes(ADF, 3);
        let new = bytes(ADF, 4);
        let disk_file = file("fl-write-disk.adf", &old);
        let adf = file("fl-write-new.adf", &new);
        let (disk, _) = df0(&disk_file, |f| f.bad_write = [12, 100].into());
        assert!(!write_disk(&disk, &adf, true, false).unwrap());
        let got = std::fs::read(&disk_file).unwrap();
        for track in 0..160u64 {
            let r = track as usize * 11 * SS..(track as usize + 1) * 11 * SS;
            let want = if [12, 100].contains(&track) { &old[r.clone()] } else { &new[r.clone()] };
            assert_eq!(&got[r], want, "track {track}");
        }
        let short = file("fl-write-short.adf", &new[..ADF - SS]);
        let e = write_disk(&disk, &short, true, false).unwrap_err();
        assert!(e.ends_with("fl-write-short.adf: size must be 901120 bytes"), "{e}");
    }

    /// Runs `test`, the test that calls this, in a process of its own and returns
    /// false. Returns true in that process. Ctrl-C stops every command in a
    /// process, and tests run at the same time.
    pub fn alone(test: &str) -> bool {
        const ALONE: &str = "OR_DM_TEST_ALONE";
        if std::env::var_os(ALONE).is_some() {
            return true;
        }
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args([test, "--exact", "--nocapture"])
            .env(ALONE, "1")
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&out.stdout);
        assert!(out.status.success() && text.contains("1 passed"), "{text}{}", String::from_utf8_lossy(&out.stderr));
        false
    }

    /// A script that calls `f` at READ number `n` after the last WRITE.
    pub fn at_read_back(n: usize, mut f: impl FnMut() + Send + 'static) -> impl FnMut(&sim::Request) -> Vec<Action> + Send {
        let (mut written, mut reads) = (false, 0);
        move |r| {
            match r.message_type {
                crate::codes::WRITE => (written, reads) = (true, 0),
                crate::codes::READ if written => {
                    reads += 1;
                    if reads == n {
                        f();
                    }
                }
                _ => {}
            }
            vec![]
        }
    }

    /// Inverts one bit of the last byte of a disk.
    pub fn change_last_byte(path: &PathBuf) {
        use std::os::unix::fs::FileExt;
        let f = open(path);
        let at = f.metadata().unwrap().len() - 1;
        let mut b = [0];
        f.read_exact_at(&mut b, at).unwrap();
        f.write_all_at(&[b[0] ^ 1], at).unwrap();
    }

    pub fn verified(disk: &Disk, data: &[u8]) -> Vec<String> {
        verify_tracks(disk, &layout_of(disk).unwrap(), data, &Skipped::default(), &mut Status { tty: false, width: 0 }).unwrap()
    }

    #[test]
    fn verifies_a_disk_that_matches() {
        for (size, name) in [(ADF, "dd"), (2 * ADF, "hd")] {
            let disk_file = file(&format!("fl-verify-{name}.adf"), &vec![0; size]);
            let adf = file(&format!("fl-verify-{name}-new.adf"), &bytes(size, 20));
            let (cfg, counts) = counted();
            let (disk, _) = df0_with(&disk_file, |_| {}, cfg);
            assert!(write_disk(&disk, &adf, true, false).unwrap());
            assert_eq!(counts.lock().unwrap().get(&crate::codes::READ), None, "not read back without --verify");
            assert!(write_disk(&disk, &adf, true, true).unwrap());
            assert!(counts.lock().unwrap()[&crate::codes::READ] >= 160);
        }
    }

    #[test]
    fn verify_finds_one_changed_byte() {
        let new = bytes(ADF, 21);
        let disk_file = file("fl-verify-changed.adf", &vec![0; ADF]);
        let adf = file("fl-verify-changed-new.adf", &new);
        let path = disk_file.clone();
        let cfg = Config {
            script: Some(Box::new(at_read_back(1, move || change_last_byte(&path)))),
            ..Config::default()
        };
        let (disk, _) = df0_with(&disk_file, |_| {}, cfg);
        assert!(!write_disk(&disk, &adf, true, true).unwrap());
        assert_eq!(verified(&disk, &new), ["Track 79 side 1: sector 10 mismatch"]);
    }

    #[test]
    fn verify_reports_sectors_it_cannot_read() {
        let new = bytes(ADF, 22);
        let disk_file = file("fl-verify-bad.adf", &vec![0; ADF]);
        let adf = file("fl-verify-bad-new.adf", &new);
        let (disk, _) = df0(&disk_file, |f| {
            f.bad_read = [135, 136].into();
            f.flip = [138].into();
        });
        assert!(!write_disk(&disk, &adf, true, true).unwrap());
        assert_eq!(verified(&disk, &new), ["Track 6 side 0: sectors 3, 4 unreadable, sector 6 mismatch"]);
    }

    #[test]
    fn a_track_that_was_not_written_does_not_verify() {
        let new = bytes(ADF, 23);
        let disk_file = file("fl-verify-unwritten.adf", &vec![0; ADF]);
        let adf = file("fl-verify-unwritten-new.adf", &new);
        let (disk, _) = df0(&disk_file, |f| f.bad_write = [12].into());
        assert!(!write_disk(&disk, &adf, true, true).unwrap());
        let want = "Track 6 side 0: sectors 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 mismatch";
        assert_eq!(verified(&disk, &new), [want]);
    }

    #[test]
    fn a_stopped_verify_says_so() {
        if !alone("floppy::tests::a_stopped_verify_says_so") {
            return;
        }
        let new = bytes(ADF, 24);
        let disk_file = file("fl-verify-stopped.adf", &vec![0; ADF]);
        let adf = file("fl-verify-stopped-new.adf", &new);
        let cfg = Config {
            script: Some(Box::new(at_read_back(5, stop::request))),
            ..Config::default()
        };
        let (disk, _) = df0_with(&disk_file, |_| {}, cfg);
        assert_eq!(write_disk(&disk, &adf, true, true).unwrap_err(), "Verify aborted.");
        assert_eq!(std::fs::read(&disk_file).unwrap(), new);
    }

    #[test]
    fn test_finds_bad_tracks() {
        let adf = file("fl-test.adf", &bytes(ADF, 5));
        let (disk, _) = df0(&adf, |f| {
            f.bad_write = [12].into();
            f.bad_read = [13 * 11 + 3, 13 * 11 + 4].into();
            f.flip = [140 * 11 + 7].into();
            f.weak = [(81, 2)].into();
        });
        let l = layout_of(&disk).unwrap();
        let mut status = Status { tty: false, width: 0 };
        let t = test_tracks(&disk, &l, 2, Findings::new(), &Skipped::default(), &mut status);
        t.result.unwrap();
        // Track 12 is written in neither pass, so it doesn't verify either.
        let lines = report("DF0", &amiga::dd(), &t.found);
        assert_eq!(lines[0], "DF0: failed, 4 retries");
        assert_eq!(
            lines[1..],
            [
                "Track 6 side 0: write failed (pass 1)",
                "Track 6 side 0: write failed (pass 2)",
                "Track 6 side 1: sectors 3, 4 unreadable (pass 1)",
                "Track 6 side 1: sectors 3, 4 unreadable (pass 2)",
                "Track 40 side 1: 2 retries (pass 1)",
                "Track 40 side 1: 2 retries (pass 2)",
                "Track 70 side 0: sector 7 mismatch (pass 1)",
                "Track 70 side 0: sector 7 mismatch (pass 2)",
            ]
        );
        // The second pass wrote the inverse of the first. Every track and
        // every pair of passes has its own pattern.
        let last = std::fs::read(&adf).unwrap();
        assert_eq!(&last[..11 * SS], &generated(pattern(0, 160, 1))[..]);
        let inverse: Vec<u8> = generated(pattern(0, 160, 0)).iter().map(|b| !b).collect();
        assert_eq!(inverse, generated(pattern(0, 160, 1)));
        assert_ne!(generated(pattern(0, 160, 0)), generated(pattern(1, 160, 0)));
        assert_ne!(generated(pattern(0, 160, 0)), generated(pattern(0, 160, 2)));
        assert!(!test_floppy(&disk, 1, options("Empty", ffs::FFS_INTL), true).unwrap());
        assert!(Session::open(disk.clone()).is_err(), "nothing written after a failure");
    }

    #[test]
    fn a_disk_that_passes_gets_a_volume() {
        let adf = file("fl-pass.adf", &bytes(ADF, 6));
        let (disk, _) = df0(&adf, |_| {});
        assert!(test_floppy(&disk, 1, options("Tested", ffs::OFS), true).unwrap());
        let mut s = Session::open(disk).unwrap();
        assert_eq!(s.first_volume_name().as_deref(), Some("Tested"));
        run(&mut s, "mkdir Tested:x").unwrap();
        let got = std::fs::read(&adf).unwrap();
        assert_eq!(&got[..4], b"DOS\0");
        // Only tracks 0 and 80 were written after the test. Track 1 still has
        // the test's pattern.
        assert_eq!(&got[11 * SS..22 * SS], &generated(pattern(1, 160, 0))[..]);
    }


    #[test]
    fn formats_an_adf_and_uses_it() {
        for (name, fs, dos) in [("fl-ffs.adf", ffs::FFS_INTL, b'\x03'), ("fl-ofs.adf", ffs::OFS, b'\x00')] {
            let path = file(name, &vec![0xEE; ADF]);
            let disk = Arc::new(Disk::new(Box::new(crate::backend::FileBackend::open(&path).unwrap())));
            assert!(format(&disk, Some(&path), options("Blank", fs), false, true).unwrap());
            assert!(check(&path).is_empty());
            assert_eq!(&std::fs::read(&path).unwrap()[..4], &[b'D', b'O', b'S', dos]);
            let mut s = Session::open(disk).unwrap();
            assert_eq!(s.first_volume_name().as_deref(), Some("Blank"));
            let pc = file(&format!("{name}.txt"), b"on a floppy\n");
            run(&mut s, &format!("put {} DF0:", pc.display())).unwrap();
            run(&mut s, "mkdir Blank:Dir").unwrap();
            let files = check(&path);
            assert_eq!(files.get(&format!("{name}.txt")).map(Vec::as_slice), Some(&b"on a floppy\n"[..]));
        }
    }

    #[test]
    fn a_disk_put_in_before_the_session_is_used() {
        let one = volume("fl-before.adf", "Before", crate::fs::ffs::empty::DOS3);
        let (disk, _floppies) = df0(&one, |f| f.changed = true);
        let mut s = Session::open(disk).unwrap();
        s.refresh().unwrap();
        assert_eq!(s.first_volume_name().as_deref(), Some("Before"));
        run(&mut s, "ls Before:").unwrap();
    }

    #[test]
    fn the_shell_starts_with_no_disk() {
        let one = volume("fl-later.adf", "Later", crate::fs::ffs::empty::DOS3);
        let (disk, floppies) = df0(&one, |f| f.disk = None);
        assert_eq!(Session::open(disk.clone()).err().as_deref(), Some("DF0: no disk"));
        let out = file("fl-none.adf", b"");
        assert_eq!(read_disk(&disk, &out, true).unwrap_err(), "DF0: no disk");
        let mut s = Session::open_shell(disk).unwrap();
        assert_eq!(s.prompt(), "DF0:> ");
        assert_eq!(run(&mut s, "ls DF0:").unwrap_err(), "DF0: no disk");
        floppies.lock().unwrap()[0].as_mut().unwrap().insert(Some(open(&one)));
        s.refresh().unwrap();
        assert_eq!(s.prompt(), "Later:> ");
        run(&mut s, "ls").unwrap();
    }

    #[test]
    fn a_disk_change_moves_the_session_to_the_new_disk() {
        let one = volume("fl-one.adf", "One", crate::fs::ffs::empty::DOS3);
        let two = volume("fl-two.adf", "Two", DOS0);
        let (disk, floppies) = df0(&one, |_| {});
        let change = |p: Option<&PathBuf>| floppies.lock().unwrap()[0].as_mut().unwrap().insert(p.map(open));
        let mut s = Session::open(disk).unwrap();
        s.start_at_first_volume();
        s.refresh().unwrap();
        assert_eq!(s.first_volume_name().as_deref(), Some("One"));
        assert_eq!(s.prompt(), "One:> ");

        change(Some(&two));
        s.refresh().unwrap();
        assert_eq!(s.prompt(), "Two:> ");
        run(&mut s, "ls Two:").unwrap();

        // A change during a command fails it, nothing reaches the new disk, and
        // the next refresh finds it.
        let before = std::fs::read(&one).unwrap();
        change(Some(&one));
        assert_eq!(run(&mut s, "mkdir Two:x").unwrap_err(), "DF0: disk swapped mid-command");
        assert_eq!(run(&mut s, "ls DF0:").unwrap_err(), "DF0: disk swapped mid-command");
        assert_eq!(std::fs::read(&one).unwrap(), before);
        s.refresh().unwrap();
        assert_eq!(s.prompt(), "One:> ");

        change(None);
        s.refresh().unwrap();
        assert_eq!(s.prompt(), "DF0:> ");
        assert_eq!(run(&mut s, "ls DF0:").unwrap_err(), "DF0: no disk");
        assert_eq!(run(&mut s, "info").unwrap_err(), "DF0: no disk");
        assert_eq!(run(&mut s, "ls").unwrap_err(), "DF0: no disk");

        let unformatted = file("fl-unformatted.adf", &bytes(ADF, 8));
        change(Some(&unformatted));
        s.refresh().unwrap();
        assert_eq!(run(&mut s, "ls").unwrap_err(), "DF0: unknown filesystem type");

        change(Some(&two));
        s.refresh().unwrap();
        assert_eq!(s.prompt(), "Two:> ");
    }

    /// The ROM reports the change, so nothing is written to the new disk.
    #[test]
    fn a_put_stops_when_an_amiga_disk_is_swapped() {
        let pc = file("fl-swap-put.bin", &bytes(20_000, 5));
        let new = volume("fl-swap-new.adf", "New", crate::fs::ffs::empty::DOS3);
        let before = std::fs::read(&new).unwrap();
        for swap in 1.. {
            let old = volume("fl-swap-old.adf", "Old", crate::fs::ffs::empty::DOS3);
            let drives: Arc<std::sync::Mutex<Option<Floppies>>> = Arc::default();
            let (floppies, mut writes, other) = (drives.clone(), 0, new.clone());
            let cfg = Config {
                script: Some(Box::new(move |r| {
                    writes += (r.message_type == crate::codes::WRITE) as usize;
                    if r.message_type == crate::codes::WRITE && writes == swap {
                        let floppies = floppies.lock().unwrap();
                        floppies.as_ref().unwrap().lock().unwrap()[0].as_mut().unwrap().insert(Some(open(&other)));
                    }
                    vec![]
                })),
                ..Config::default()
            };
            let (disk, f) = df0_with(&old, |_| {}, cfg);
            *drives.lock().unwrap() = Some(f);
            let r = run(&mut Session::open(disk).unwrap(), &format!("put {} DF0:", pc.display()));
            assert_eq!(std::fs::read(&new).unwrap(), before);
            if r.is_ok() {
                assert!(swap > 3, "{swap}");
                break;
            }
            assert_eq!(r.unwrap_err(), "DF0: disk swapped mid-command");
        }
    }

    #[test]
    fn media_changed_notification_discards_cached_sectors() {
        let one = volume("fl-notify-one.adf", "One", crate::fs::ffs::empty::DOS3);
        let two = volume("fl-notify-two.adf", "Two", DOS0);
        let cfg = Config {
            poll: std::time::Duration::from_millis(100),
            ..Config::default()
        };
        let (disk, floppies) = df0_with(&one, |_| {}, cfg);
        assert_eq!(&disk.read(0, 4).unwrap(), b"DOS\x03");
        floppies.lock().unwrap()[0].as_mut().unwrap().insert(Some(open(&two)));
        // The NOPs that keep the session open receive the notification.
        thread::sleep(std::time::Duration::from_millis(1200));
        let e = disk.read(0, 4).unwrap_err();
        assert_eq!(Fault::of(&e), Some(Fault::MediaChanged));
    }

    #[test]
    fn a_write_protected_disk_is_read_only() {
        let adf = volume("fl-protected.adf", "Locked", crate::fs::ffs::empty::DOS3);
        let before = std::fs::read(&adf).unwrap();
        let (disk, _) = df0(&adf, |f| f.write_protected = true);
        let mut s = Session::open(disk.clone()).unwrap();
        run(&mut s, "ls Locked:").unwrap();
        assert_eq!(run(&mut s, "mkdir Locked:x").unwrap_err(), "DF0: write-protected");
        let other = file("fl-protected-other.adf", &bytes(ADF, 6));
        assert_eq!(write_disk(&disk, &other, true, false).unwrap_err(), "DF0: write-protected");
        assert_eq!(test_floppy(&disk, 1, options("Empty", ffs::FFS_INTL), true).unwrap_err(), "DF0: write-protected");
        assert_eq!(std::fs::read(&adf).unwrap(), before);
    }

    fn found(entries: &[(usize, u32, Option<&str>, u32)]) -> Findings {
        entries
            .iter()
            .map(|&(track, pass, failure, retries)| {
                let failure = failure.map(String::from);
                ((track, pass), Found { failure, retries })
            })
            .collect()
    }

    #[test]
    fn test_report_without_retries() {
        assert_eq!(report("DF0", &amiga::dd(), &found(&[])), ["DF0: passed"]);
    }

    #[test]
    fn test_report_passes_with_retries() {
        let f = found(&[(80, 2, None, 1), (13, 1, None, 2)]);
        assert_eq!(
            report("DF0", &amiga::dd(), &f),
            [
                "DF0: passed, 3 retries",
                "Track 6 side 1: 2 retries (pass 1)",
                "Track 40 side 0: 1 retry (pass 2)",
            ]
        );
    }

    #[test]
    fn test_report_has_a_line_for_each_pass() {
        let bad = Some("sector 3 unreadable");
        let f = found(&[(13, 1, bad, 4), (13, 2, bad, 4), (80, 2, None, 1)]);
        assert_eq!(
            report("DF0", &amiga::dd(), &f),
            [
                "DF0: failed, 1 retry",
                "Track 6 side 1: sector 3 unreadable (pass 1)",
                "Track 6 side 1: sector 3 unreadable (pass 2)",
                "Track 40 side 0: 1 retry (pass 2)",
            ]
        );
    }

    #[test]
    fn retries_of_a_track_are_added() {
        let mut f = Findings::new();
        add(&mut f, (13, 1), 2, None);
        add(&mut f, (13, 1), 2, Some("write failed".into()));
        add(&mut f, (13, 1), 0, Some("sector 3 unreadable".into()));
        add(&mut f, (14, 1), 0, None);
        assert_eq!(f[&(13, 1)].retries, 4);
        assert_eq!(f[&(13, 1)].failure.as_deref(), Some("write failed"));
        assert_eq!(f.len(), 1);
    }
}

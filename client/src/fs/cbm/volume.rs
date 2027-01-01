//! Empty CBM DOS disks: how a drive, the Disk Manager ROM or an image file gets one.

use std::io;

use super::{Format, disk_id, disk_name};
use crate::backend::{Backend, Fault};
use crate::cbm_dos;
use crate::codes::{DRIVE_COMMAND, FORMAT_TRACK, TRACK_ERROR};
use crate::disk::Disk;
use crate::floppy::{Status, check_protected, fail};
use crate::layout::{Layout, Track};
use crate::stop;
use crate::volume::{Empty, NotFormatted, Options, STOPPED, Volume, show_formatting, write_sectors};

#[derive(Debug)]
struct CbmVolume {
    format: &'static Format,
    name: Vec<u8>,
    id: [u8; 2],
}

pub fn new(format: &'static Format, o: &Options) -> Result<Volume, String> {
    let name = disk_name(o.name.unwrap_or("Empty"))?;
    let shown = String::from_utf8_lossy(&name).into_owned();
    let id = o.id.map_or_else(|| Ok(random_id()), disk_id)?;
    Ok(Volume::new_of(shown, CbmVolume { format, name, id }))
}

/// The volume of a disk that a copy is then written over.
pub fn for_copy(format: &'static Format, id: [u8; 2]) -> Volume {
    Volume::new_of("COPY".into(), CbmVolume { format, name: b"COPY".to_vec(), id })
}

impl Empty for CbmVolume {
    fn id(&self) -> Option<Vec<u8>> {
        Some(self.id.to_vec())
    }

    fn filesystem(&self) -> String {
        self.format.describe()
    }

    fn format(&self, disk: &Disk, layout: &Layout, dev: &str) -> Result<(), String> {
        let Self { format, name, id } = self;
        if disk.supports(FORMAT_TRACK) {
            format_cbm_tracks(disk, layout, format, name, *id)
        } else if disk.supports(DRIVE_COMMAND) {
            format_cbm(disk, dev, layout, name, *id)
        } else {
            write_image(disk, layout, format, name, *id)
        }
    }

    fn write(&self, disk: &Disk, layout: &Layout) -> Result<(), String> {
        let Self { format, name, id } = self;
        if disk.supports(DRIVE_COMMAND) {
            return disk
                .raw(|b| {
                    let dos1 = b.model().is_some_and(|m| m.dos1);
                    let write = if dos1 { quick_format_2040 } else { write_directory };
                    write(b, layout, format, name)
                })
                .map_err(|e| fail(disk, &e));
        }
        // The drive's own quick format keeps the disk's ID.
        let id = header(disk, layout, format).ok().and_then(|h| format.id(&h)).unwrap_or(*id);
        write_sectors(disk, format.empty(layout, name, id))
    }

    fn before_test(&self, disk: &Disk, layout: &Layout, dev: &str) -> Result<Vec<usize>, NotFormatted> {
        if !disk.supports(DRIVE_COMMAND) {
            return Ok(Vec::new());
        }
        if disk.supports(FORMAT_TRACK) {
            return format_for_test(disk, layout, self.format, self.id).map_err(NotFormatted::Stopped);
        }
        check_protected(disk).map_err(NotFormatted::Unchanged)?;
        format_cbm(disk, dev, layout, b"TEST", self.id).map_err(NotFormatted::Partial)?;
        Ok(Vec::new())
    }

    /// The drive's DOS reads from the directory's track that the disk has two sides.
    /// Without it, every track of the second side would fail.
    fn can_test(&self, layout: &Layout, bad: &[usize]) -> bool {
        let header = self.format.header(layout);
        !super::is_two_sided(layout) || !bad.iter().any(|&n| Some(layout.tracks()[n].first) == header)
    }

    /// The drive
    /// still has the DOS version of the format before the test, so it writes a
    /// header the format command accepts. A 2040's quick format drives the head
    /// against its stop, as the format before the test did, so the directory's
    /// track is written without it, with zeros in the sectors that aren't used.
    fn write_after_test(&self, disk: &Disk, layout: &Layout) -> Result<(), String> {
        let Self { format, name, id } = self;
        let dos1 = disk.raw(|b| Ok(b.model().is_some_and(|m| m.dos1))).map_err(|e| fail(disk, &e))?;
        if dos1 {
            return disk.raw(|b| write_directory_track(b, layout, format, name, *id)).map_err(|e| fail(disk, &e));
        }
        if !format.is_hard_disk()
            && let Some(header) = format.header(layout)
        {
            write_sectors(disk, vec![(header, format.blank_header(disk.sector_size()))])?;
        }
        self.write(disk, layout)
    }
}

/// The header sector of a CBM DOS disk.
pub fn header(disk: &Disk, layout: &Layout, format: &Format) -> io::Result<Vec<u8>> {
    let size = disk.sector_size();
    let (track, sector) = match format.is_hard_disk() {
        true => format.header_in(&disk.read(0, size)?),
        false => format.header_address(),
    };
    let track = layout.track(track).ok_or(io::ErrorKind::NotFound)?;
    disk.read((track.first + sector as u64) * size as u64, size)
}

/// Has a Commodore drive format a disk with its own command.
fn format_cbm(disk: &Disk, dev: &str, layout: &Layout, name: &[u8], id: [u8; 2]) -> Result<(), String> {
    show_formatting(disk, dev);
    disk.raw(|b| cbm_dos::format(b, layout, name, id)).map_err(|e| fail(disk, &e))
}

/// Formats a Commodore disk a track at a time, and writes an empty directory.
fn format_cbm_tracks(disk: &Disk, layout: &Layout, format: &Format, name: &[u8], id: [u8; 2]) -> Result<(), String> {
    let mut status = Status::new();
    let r = (|| {
        format_tracks(disk, layout, format, id, 1, &mut status, |_, e| Err(e))?;
        let mut sectors = format.empty(layout, name, id);
        let header = sectors.remove(sectors.iter().position(|s| Some(s.0) == format.header(layout)).expect("a header"));
        disk.raw(|b| {
            read_new_disk(b, &header)?;
            sectors.iter().try_for_each(|(n, data)| b.write(*n, data))?;
            read_disk(b)
        })
    })();
    if r.is_ok() {
        status.show("Writing: 100%".to_string());
    }
    status.end();
    r.map_err(|e| match e.kind() {
        io::ErrorKind::Interrupted => STOPPED.to_string(),
        _ => fail(disk, &e),
    })
}

/// Formats a Commodore disk a track at a time for a test. Returns the tracks that
/// failed, counted from 0 in the layout.
pub fn format_for_test(disk: &Disk, layout: &Layout, format: &Format, id: [u8; 2]) -> io::Result<Vec<usize>> {
    let mut status = Status::new();
    let mut bad = Vec::new();
    let r = format_tracks(disk, layout, format, id, 0, &mut status, |n, _| {
        bad.push(n);
        Ok(())
    });
    if r.is_ok() {
        status.show("Writing: 100%".to_string());
    }
    status.end();
    r?;
    let header = format.header(layout).expect("the layout has the directory track");
    let blank = format.blank_header(disk.sector_size());
    // The drive can find the ID on a track whose header sector can't be read.
    let no_header = bad.iter().any(|&n| layout.tracks()[n].first == header);
    disk.raw(|b| if no_header { cbm_dos::initialise(b).map(|_| ()) } else { read_new_disk(b, &(header, blank)) })?;
    Ok(bad)
}

/// Has the Disk Manager ROM format every track of a Commodore disk. `failed` is
/// called with each track that can't be formatted, counted from 0, and stops the
/// format with an error. `more` is the steps after the tracks, for the progress.
///
/// A 5.25 inch drive returns the same error for a track with nothing on it as for
/// no disk. The disk is there if another track can be read or formatted.
fn format_tracks(
    disk: &Disk,
    layout: &Layout,
    format: &Format,
    id: [u8; 2],
    more: usize,
    status: &mut Status,
    mut failed: impl FnMut(usize, io::Error) -> io::Result<()>,
) -> io::Result<()> {
    disk.raw(|b| {
        b.set_layout(layout.clone());
        Ok(())
    })?;
    let tracks = layout.tracks();
    let format_track = |t: &Track| disk.raw(|b| b.format_track(t, id));
    let directory = layout.track(format.header_address().0).expect("the layout has the directory track");
    // A track that can be read, and the result for the directory's track once it has
    // been formatted before its turn.
    let (mut good, mut early) = (None, None);
    for (n, track) in tracks.iter().enumerate() {
        stop::check()?;
        status.show(format!("Writing: {}%", n * 100 / (tracks.len() + more)));
        let r = if track.number == directory.number { early.take() } else { None };
        let Err(e) = r.unwrap_or_else(|| format_track(track)) else {
            good = Some(track);
            continue;
        };
        match failure(&e) {
            Failure::Other => return Err(e),
            Failure::Track => {}
            Failure::Nothing(_) => {
                let r = match good {
                    Some(t) => disk.raw(|b| b.read(t.first, &mut vec![0; t.sector_size])),
                    None => format_track(directory),
                };
                match r.as_ref().map_err(failure) {
                    Err(Failure::Nothing(message)) => return Err(Fault::Unreadable(message).error()),
                    // The drive found something on a track it couldn't read.
                    Err(Failure::Other) if good.is_none() || !is_drive_error(&r) => return r,
                    _ => {}
                }
                if good.is_none() {
                    good = r.is_ok().then_some(directory);
                    early = Some(r);
                }
            }
        }
        failed(n, e)?;
    }
    Ok(())
}

fn is_drive_error(r: &io::Result<()>) -> bool {
    r.as_ref().is_err_and(|e| matches!(Fault::of(e), Some(Fault::Drive { .. })))
}

/// The part of a Commodore disk that an error from formatting or reading a
/// track is about.
enum Failure {
    /// Part of the track.
    Track,
    /// The entire track, or no disk. This is the drive's message.
    Nothing(String),
    Other,
}

fn failure(e: &io::Error) -> Failure {
    match Fault::of(e) {
        Some(Fault::Drive { status: TRACK_ERROR, .. }) => Failure::Track,
        Some(Fault::Drive { message, .. }) if cbm_dos::number(&message) == Some(cbm_dos::NO_SYNC) => Failure::Nothing(message),
        _ => Failure::Other,
    }
}

/// Has a drive's DOS read a disk that the Disk Manager ROM has formatted, for its
/// ID, and writes its header. The DOS then reads the disk's version and sides.
fn read_new_disk(b: &mut dyn Backend, (n, header): &(u64, Vec<u8>)) -> io::Result<()> {
    read_disk(b)?;
    b.write(*n, header)?;
    read_disk(b)
}

fn read_disk(b: &mut dyn Backend) -> io::Result<()> {
    match cbm_dos::initialise(b)? {
        None => Ok(()),
        Some(why) => Err(Fault::Unreadable(why).error()),
    }
}

/// Writes an empty disk to an image file.
fn write_image(disk: &Disk, layout: &Layout, format: &Format, name: &[u8], id: [u8; 2]) -> Result<(), String> {
    for track in layout.tracks() {
        disk.raw(|b| b.write(track.first, &vec![0; track.bytes()])).map_err(|e| fail(disk, &e))?;
    }
    write_sectors(disk, format.empty(layout, name, id))
}

/// A disk ID, which a drive uses to detect a changed disk.
fn random_id() -> [u8; 2] {
    use std::hash::{BuildHasher, RandomState};
    const CHARACTERS: &[u8; 36] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    let n = RandomState::new().hash_one(0u8) as usize;
    [CHARACTERS[n % 36], CHARACTERS[n / 36 % 36]]
}

/// Writes the directory's track of an empty disk as a 2040's DOS does, with zeros in the
/// sectors that aren't used.
fn write_directory_track(b: &mut dyn Backend, layout: &Layout, format: &Format, name: &[u8], id: [u8; 2]) -> io::Result<()> {
    let track = layout.track(format.header_address().0).expect("the layout has the directory track");
    let mut data = vec![0; track.bytes()];
    for (n, sector) in format.empty(layout, name, id) {
        data[(n - track.first) as usize * track.sector_size..][..track.sector_size].copy_from_slice(&sector);
    }
    b.write(track.first, &data)
}

/// Does what a 2040's own quick format does, which would drive the head against its stop.
/// The new directory has the ID that is in the sectors' headers.
fn quick_format_2040(b: &mut dyn Backend, layout: &Layout, format: &Format, name: &[u8]) -> io::Result<()> {
    if let Some(why) = cbm_dos::initialise(b)? {
        return Err(io::Error::other(why));
    }
    let id = b.sector_id()?;
    write_directory_track(b, layout, format, name, id)
}

/// Has a Commodore drive write an empty directory. The drive requires the DOS
/// version on the disk to be its own, so a header sector that has it is written
/// to a disk that doesn't.
fn write_directory(b: &mut dyn Backend, layout: &Layout, format: &Format, name: &[u8]) -> io::Result<()> {
    match cbm_dos::format_quick(b, name) {
        Err(e) if cbm_dos::number(&e.to_string()) == Some(cbm_dos::DOS_MISMATCH) => {
            match b.accept_version() {
                Ok(()) => {}
                // A drive whose memory addresses the client doesn't have. The error
                // is its own.
                Err(unsupported) if unsupported.kind() == io::ErrorKind::Unsupported => return Err(e),
                Err(e) => return Err(e),
            }
            let header = format.header(layout).ok_or(io::ErrorKind::NotFound)?;
            b.write(header, &format.blank_header(b.sector_size()))?;
            cbm_dos::format_quick(b, name)
        }
        r => r,
    }
}

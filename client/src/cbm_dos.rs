//! Commands for a Commodore drive's own DOS, and its replies.
//!
//! What each command does here was checked against the DOS of a 1541, 1570, 1571
//! and 1581 in VICE.

use std::io;
use std::time::Duration;

use crate::backend::{Backend, Fault};
use crate::drive::{self, SERIAL};
pub use crate::drive::Model;
use crate::fs::cbm;
use crate::layout::Layout;

/// The longest a command other than a full format takes. A 1541 is busy for up
/// to 15 seconds with a bad sector.
pub const LIMIT: Duration = Duration::from_secs(30);

/// The longest a full format takes. A 1581 takes about 100 seconds.
pub const FORMAT_LIMIT: Duration = Duration::from_secs(300);

/// The same for a drive with 77 tracks on a side, and for a hard disk. A D9090 takes
/// about 80 minutes.
pub const FORMAT_LIMIT_77: Duration = Duration::from_secs(900);
pub const FORMAT_LIMIT_HARD_DISK: Duration = Duration::from_secs(7200);

/// The first reply number that is an error.
const FIRST_ERROR: u8 = 20;

/// The errors from reading a disk.
const READ_ERRORS: std::ops::RangeInclusive<u8> = 20..=29;

/// The sector's header isn't on the track. An unformatted track can also return this and
/// BAD_HEADER, for noise that the drive detects as a sync mark.
pub const NO_HEADER: u8 = 20;
/// Nothing on the track, which is also the reply with no disk in the drive.
pub const NO_SYNC: u8 = 21;
/// The sector has a header and no data.
pub const NO_DATA: u8 = 22;
pub const WRITE_PROTECT_ON: u8 = 26;
/// The sector's header has the wrong checksum.
pub const BAD_HEADER: u8 = 27;
/// The ID in the sector's header isn't the one the drive last read.
pub const ID_MISMATCH: u8 = 29;
/// The disk's DOS version isn't the drive's. The same number is the message
/// after a reset, which contains the drive's DOS version.
pub const DOS_MISMATCH: u8 = 73;
pub const DRIVE_NOT_READY: u8 = 74;
/// A track or sector the disk doesn't have.
pub const ILLEGAL_SECTOR: u8 = 66;

/// A reply without its carriage return.
pub fn text(reply: &[u8]) -> String {
    let s: String = reply.iter().map(|&b| if (b' '..=b'~').contains(&b) { b as char } else { ' ' }).collect();
    s.trim().to_string()
}

/// The number a message starts with, for example 23 in `23,READ ERROR,18,00`.
pub fn number(message: &str) -> Option<u8> {
    message.split(',').next()?.parse().ok()
}

/// The sector of `track` that a message is about, for example 0 in
/// `23,READ ERROR,18,00`. The DOS of some units ends it with the drive's number.
pub fn sector(message: &str, track: u16) -> Option<u32> {
    let mut place = message.split(',').skip(2).map(str::trim);
    (place.next()?.parse() == Ok(track)).then_some(())?;
    place.next()?.parse().ok()
}

/// The drive's number in its unit, as a command has it.
fn drive_number(b: &dyn Backend) -> u8 {
    b'0' + b.drive().map_or(0, |d| d.number)
}

/// The addresses in a drive's memory that the client uses.
#[derive(Debug, PartialEq)]
pub struct Memory {
    /// The address of the port with its write protect sensor, and the bit that
    /// is clear for a protected disk.
    pub protect: (u16, u8),
    /// The address of its copy of the disk's DOS version.
    pub version: u16,
}

/// The addresses that show whether the disk was changed. They are drive 0's, and drive 1's
/// follow them.
#[derive(Debug, PartialEq)]
pub struct Changes {
    /// The byte that is set when the disk is taken out or put in, and cleared when the
    /// drive next reads one.
    pub flag: u16,
    /// The high byte of its count of the disk's free blocks. Its DOS counts them when it
    /// reads a disk.
    pub free_count: u16,
}

impl Model {
    /// The model with this name in its message after a reset.
    pub fn of(name: &str) -> Option<&'static Model> {
        drive::DRIVES.iter().find(|m| m.in_model.iter().any(|n| name.contains(n)))
    }

    pub fn layouts(&self) -> Vec<Layout> {
        self.layouts.iter().map(|l| l()).collect()
    }

    pub fn also_reads(&self) -> Vec<Layout> {
        self.also_reads.iter().map(|l| l()).collect()
    }

    pub fn format_limit(&self) -> Duration {
        self.format_limit
    }

    /// Whether the client has its memory addresses.
    pub fn has_memory(&self) -> bool {
        self.memory.is_some()
    }

    /// Whether it has to read a disk's map after the client has written to the disk.
    pub fn keeps_map(&self) -> bool {
        self.keeps_map
    }

    /// Whether it records that the disk was taken out or put in.
    pub fn records_changes(&self) -> bool {
        self.changes.is_some()
    }

    /// Whether it has a mode for each number of sides.
    pub fn two_sided(&self) -> bool {
        self.layouts.len() > 1
    }
}

/// The drive and its DOS in the message after a reset, for example
/// `CBM DOS V2.6 1541` in `73,CBM DOS V2.6 1541,00,00`.
pub fn model(message: &str) -> &str {
    match number(message) {
        Some(_) => message.split(',').nth(1).unwrap_or("").trim(),
        None => message.trim(),
    }
}

/// Sends a command and returns the drive's message, whether or not it is an
/// error.
fn message(b: &mut dyn Backend, command: &[u8], timeout: Duration) -> io::Result<String> {
    Ok(text(&b.drive_command(command, timeout)?))
}

fn is_error(message: &str) -> bool {
    number(message).is_none_or(|n| n >= FIRST_ERROR)
}

/// Sends a command. An error is the drive's message.
fn run(b: &mut dyn Backend, command: &[u8], timeout: Duration) -> io::Result<()> {
    let m = message(b, command, timeout)?;
    match number(&m) {
        Some(WRITE_PROTECT_ON) => Err(Fault::WriteProtected.error()),
        Some(DRIVE_NOT_READY) => Err(Fault::NoMedia.error()),
        _ if is_error(&m) => Err(io::Error::other(m)),
        _ => Ok(()),
    }
}

/// Has the drive read the disk's ID and DOS version, which it compares with
/// those of each sector it reads or writes. Returns the drive's message when it
/// can't. A 5.25 inch drive returns the same one for no disk and for an
/// unformatted disk.
pub fn initialise(b: &mut dyn Backend) -> io::Result<Option<String>> {
    let command = [b'I', drive_number(b)];
    let m = message(b, &command, LIMIT)?;
    if number(&m) == Some(DRIVE_NOT_READY) {
        return Err(Fault::NoMedia.error());
    }
    Ok(is_error(&m).then_some(m))
}

/// Selects a two-sided drive's mode. In the one-sided mode it can't reach the
/// second side. It uses the second side of a disk once `initialise` has found
/// that the disk has one.
///
/// The drive then reads the disk. An error from that is for `initialise` to find,
/// as the drive has changed its mode.
pub fn select_sides(b: &mut dyn Backend, two: bool) -> io::Result<()> {
    let m = message(b, if two { b"U0>M1" } else { b"U0>M0" }, LIMIT)?;
    match number(&m) {
        Some(n) if n < FIRST_ERROR || READ_ERRORS.contains(&n) || n == DRIVE_NOT_READY => Ok(()),
        _ => Err(io::Error::other(m)),
    }
}

/// The command that reads or writes one byte of the drive's memory.
fn memory(command: &[u8; 3], address: u16) -> Vec<u8> {
    let [lo, hi] = address.to_le_bytes();
    [&command[..], &[lo, hi, 1]].concat()
}

/// Whether the disk is write-protected, from the drive's sensor. False for a drive
/// whose memory addresses the client doesn't have, which fails to write to one.
pub fn write_protected(b: &mut dyn Backend, model: &Model) -> io::Result<bool> {
    let Some(Memory { protect: (port, not_protected), .. }) = model.memory else { return Ok(false) };
    let reply = b.drive_command(&memory(b"M-R", port), LIMIT)?;
    Ok(reply.first().is_some_and(|b| b & not_protected == 0))
}

/// The ID in the headers of the disk's sectors, which a 5.25 inch drive last read.
pub fn sector_id(b: &mut dyn Backend, model: Option<&Model>) -> io::Result<[u8; 2]> {
    let id = model.map_or(SERIAL.id, |m| m.id) + 2 * b.drive().map_or(0, |d| d.number as u16);
    let mut byte = |at| b.drive_command(&memory(b"M-R", id + at), LIMIT).map(|r| r.first().copied().unwrap_or(0));
    Ok([byte(0)?, byte(1)?])
}

/// Whether the disk has been changed since the drive last read one. None for a drive
/// that doesn't record it.
pub fn disk_changed(b: &mut dyn Backend, model: &Model) -> io::Result<Option<bool>> {
    let Some(changes) = &model.changes else { return Ok(None) };
    let command = memory(b"M-R", of_drive(b, changes.flag));
    let reply = b.drive_command(&command, LIMIT)?;
    // A reply ends with a carriage return, and a 0 can be left out before it.
    Ok(Some(reply.first().is_some_and(|&b| b != 0 && b != b'\r')))
}

/// An address in `Changes`, for the drive with this number in its unit.
fn of_drive(b: &dyn Backend, address: u16) -> u16 {
    address + b.drive().map_or(0, |d| d.number as u16)
}

/// More free blocks than any disk has.
const MARK: u8 = 0xFF;

/// Changes the drive's count of the disk's free blocks to one that no disk has. It's gone once
/// the drive's DOS has read a disk by itself, which also clears what `disk_changed` finds. Only
/// DOS's own files use the count. Returns the count, for `set_free_count` to put back.
pub fn mark(b: &mut dyn Backend, model: &Model) -> io::Result<u8> {
    let was = free_count(b, model)?;
    set_free_count(b, model, MARK)?;
    Ok(was)
}

pub fn is_marked(b: &mut dyn Backend, model: &Model) -> io::Result<bool> {
    Ok(free_count(b, model)? == MARK)
}

pub fn set_free_count(b: &mut dyn Backend, model: &Model, count: u8) -> io::Result<()> {
    let command = [memory(b"M-W", free_count_at(b, model)?), vec![count]].concat();
    run(b, &command, LIMIT)
}

fn free_count(b: &mut dyn Backend, model: &Model) -> io::Result<u8> {
    let command = memory(b"M-R", free_count_at(b, model)?);
    Ok(b.drive_command(&command, LIMIT)?.first().copied().unwrap_or(0))
}

fn free_count_at(b: &dyn Backend, model: &Model) -> io::Result<u16> {
    let changes = model.changes.as_ref().ok_or(io::ErrorKind::Unsupported)?;
    Ok(of_drive(b, changes.free_count))
}

/// Makes the drive write to a disk whose DOS version isn't its own, until it
/// next reads the version from a disk.
pub fn accept_version(b: &mut dyn Backend, model: &Model) -> io::Result<()> {
    let places = model.memory.as_ref().ok_or(io::ErrorKind::Unsupported)?;
    let own = cbm::for_layout(&model.layouts[0]()).expect("a Commodore disk").version;
    run(b, &[memory(b"M-W", places.version), vec![own]].concat(), LIMIT)
}

/// Whether a Commodore drive failed a write because the disk's DOS version
/// isn't its own.
pub fn dos_mismatch(e: &io::Error) -> bool {
    matches!(Fault::of(e), Some(Fault::Drive { message, .. })
        if number(&message) == Some(DOS_MISMATCH))
}

/// Formats every track of a disk with `layout`, which is one the drive has, and
/// writes an empty directory.
pub fn format(b: &mut dyn Backend, layout: &Layout, name: &[u8], id: [u8; 2]) -> io::Result<()> {
    let single_sided = b.layouts().len() > 1 && layout.kind != b.layouts()[0].kind;
    if single_sided {
        select_sides(b, false)?;
    }
    let command = [&[b'N', drive_number(b), b':'], name, b",", &id].concat();
    let limit = b.format_limit();
    let formatted = run(b, &command, limit);
    if single_sided {
        select_sides(b, true)?;
        initialise(b)?;
    }
    formatted?;
    b.set_layout(layout.clone());
    Ok(())
}

/// Writes an empty directory to a disk that is already formatted. It fails with
/// DOS_MISMATCH when the disk's DOS version isn't the drive's.
pub fn format_quick(b: &mut dyn Backend, name: &[u8]) -> io::Result<()> {
    let command = [&[b'N', drive_number(b), b':'], name].concat();
    run(b, &command, LIMIT)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn messages() {
        assert_eq!(text(b"00, OK,00,00\r"), "00, OK,00,00");
        assert_eq!(number("26, WRITE PROTECT ON,18,00"), Some(26));
        assert_eq!(number("CBM"), None);
        assert_eq!(sector("23,READ ERROR,18,07", 18), Some(7));
        assert_eq!(sector("23,READ ERROR,18,07", 1), None);
        assert_eq!(sector("", 1), None);
        assert_eq!(sector("23,READ ERROR,18,07,1", 18), Some(7));
        assert_eq!(sector("23,READ ERROR,18,07,1", 7), None);
        assert_eq!(model("73,CBM DOS V2.6 1541,00,00"), "CBM DOS V2.6 1541");
        let layouts = |name| Model::of(name).map(|m| m.layouts().iter().map(|l| l.kind).collect::<Vec<_>>());
        for (name, want) in [
            ("CBM DOS V2.6 V170", &["1541"][..]),
            ("CBM DOS V2.6 1541", &["1541"]),
            ("CBM DOS V3.0 1570", &["1541"]),
            ("CBM DOS V3.0 1571", &["1571", "1541"]),
            ("COPYRIGHT CBM DOS V10 1581", &["1581"]),
            ("CBM DOS V1 2040", &["2040"]),
            ("CBM DOS V2 4040", &["1541"]),
            ("CBM DOS V2.6 2031", &["1541"]),
            ("CBM DOS V2.5 8050", &["8050"]),
            ("CBM DOS V2.7 8250", &["8250"]),
            ("CBM DOS V3.0 D9060", &["D9060"]),
            ("CBM DOS V3.0 D9090", &["D9090"]),
        ] {
            assert_eq!(layouts(name).as_deref(), Some(want), "{name}");
        }
        assert_eq!(layouts("SD2IEC V1.0.0ATMEGA1284P-24"), None);
        assert!(is_error("21,READ ERROR,18,00"));
        assert!(!is_error("01, FILES SCRATCHED,00,00"));
    }
}

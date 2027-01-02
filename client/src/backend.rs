//! Sector devices the disk is read from and written to.

use crate::system::Machine;
use std::collections::BTreeMap;
use std::fs::{File, OpenOptions};
use std::io;
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use crate::cbm_dos;
use crate::codes::{DRIVE_ABSENT, DRIVE_ERROR, DRIVE_TIMEOUT};
use crate::image::{self, TwoMg};
use crate::layout::{Access, HARD_DISK_SECTOR, Layout, Run, Track, amiga, apple};
use crate::pipe::Drive;

/// A disk addressed in sectors, counted from 0 in the order of an image.
///
/// Calls block until the device has completed them. The device may be slow and
/// remote so callers batch sectors into as few calls as they can.
pub trait Backend: Send {
    fn sector_size(&self) -> usize;

    fn sector_count(&self) -> u64;

    /// Most sectors a single read or write may cover.
    fn max_sectors(&self) -> u32;

    /// Fills `buf` from consecutive sectors starting at `lba`. `buf` is a whole
    /// number of sectors.
    fn read(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()>;

    /// The same with one try for each sector, where the drive's DOS makes several.
    fn read_once(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()> {
        self.read(lba, buf)
    }

    /// Writes `buf` to consecutive sectors starting at `lba`, returning only
    /// once the device has written them. `buf` is a whole number of sectors.
    fn write(&mut self, lba: u64, buf: &[u8]) -> io::Result<()>;

    /// Writes sectors by LBA, in any order. Those next to each other, on the same track of
    /// a floppy disk, are written together. After an error any of them can have been written.
    fn write_sectors(&mut self, sectors: &BTreeMap<u64, &[u8]>) -> io::Result<()> {
        write_runs(self.max_sectors(), sectors, |lba, data| self.write(lba, data))
    }

    /// Fails with `Fault::MediaChanged` if the disk was changed during the last write.
    /// `write_sectors` does the same check before it writes to another track.
    fn check_disk(&mut self) -> io::Result<()> {
        Ok(())
    }

    /// Has the check for a changed disk before the first write read this sector again. `data` is
    /// what was in it.
    fn compare(&mut self, _lba: u64, _data: &[u8]) {}

    /// The device's end state, set when it can no longer be used.
    fn ended(&self) -> Arc<Ended>;

    /// The disk's name in messages: the drive's name, for example `HD0`, or the
    /// image file's path.
    fn source(&self) -> String;

    /// The name of a floppy drive, for example `DF0`.
    fn floppy(&self) -> Option<&str> {
        None
    }

    /// The media in the drive. A floppy drive is queried each time, and fails
    /// with `Fault::MediaChanged` once after the disk has changed. After that
    /// `sector_count` is the new disk's.
    fn media(&mut self) -> io::Result<Media> {
        Ok(Media {
            present: true,
            write_protected: false,
            unreadable: None,
        })
    }

    /// Whether the Disk Manager ROM has reported a media change since the last
    /// call. The sectors cached for the drive are then stale.
    fn take_media_changed(&mut self) -> bool {
        false
    }

    /// Whether the disk in a drive with its own DOS has been changed since the
    /// drive last read one. Such a drive reports a change only when it is
    /// queried.
    fn disk_changed(&mut self) -> io::Result<bool> {
        Ok(false)
    }

    /// The layout of a floppy disk or an image of one. None for a hard disk,
    /// and for a drive with no disk in it.
    fn layout(&self) -> Option<Layout> {
        None
    }

    /// The layouts of the disks the drive can write. It formats the first.
    fn layouts(&self) -> Vec<Layout> {
        self.layout().into_iter().collect()
    }

    /// The sectors of the track with sector `lba`, for a drive that reads an entire track as
    /// quickly as a few sectors.
    fn track_of(&self, _lba: u64) -> Option<std::ops::Range<u64>> {
        None
    }

    /// The requests that read or write `run` of a track, in the order to send them.
    fn requests_for(&self, track: &Track, run: Run, access: Access) -> Vec<Run> {
        track.requests(run, self.max_sectors(), access, false)
    }

    /// `sectors` of a track as the sets that `read_set` and `write_set` have, in the order to send them. None
    /// when requests have sectors that are next to each other.
    fn sets_for(&mut self, _track: &Track, _sectors: &[u32], _access: Access) -> io::Result<Option<Vec<Vec<u32>>>> {
        Ok(None)
    }

    /// Reads the sectors `set` of a track in one request. Returns their data in the same order.
    fn read_set(&mut self, _track: &Track, _set: &[u32]) -> io::Result<Vec<u8>> {
        Err(io::ErrorKind::Unsupported.into())
    }

    /// Writes the sectors `set` of a track in one request. `data` has them in the same order.
    fn write_set(&mut self, _track: &Track, _set: &[u32], _data: &[u8]) -> io::Result<()> {
        Err(io::ErrorKind::Unsupported.into())
    }

    /// The longest a drive with its own DOS takes to format a disk.
    fn format_limit(&self) -> Duration {
        cbm_dos::FORMAT_LIMIT
    }

    /// Whether `layouts` is from the drive's model, not from the disk in it.
    fn model(&self) -> Option<&'static crate::drive::Model> {
        None
    }

    /// Whether `media` detects a write-protected disk in a drive with its own DOS.
    fn detects_protection(&self) -> bool {
        false
    }

    /// The layout of a disk with 40 tracks, for a drive whose DOS has 35, when the
    /// Disk Manager ROM accesses them without it.
    fn forty_tracks(&self) -> Option<Layout> {
        None
    }

    /// The ID in the headers of the disk's sectors, from a drive with its own DOS.
    /// The one in the directory's header can be another disk's, copied.
    fn sector_id(&mut self) -> io::Result<[u8; 2]> {
        Err(io::ErrorKind::Unsupported.into())
    }

    /// Changes the layout to one of `layouts`, after the disk has been formatted
    /// with it or for an image of that layout to be written.
    fn set_layout(&mut self, _layout: Layout) {}

    /// Makes a drive with its own DOS write to a disk whose DOS version isn't
    /// its own.
    fn accept_version(&mut self) -> io::Result<()> {
        Err(io::ErrorKind::Unsupported.into())
    }

    /// Whether the drive supports the request with this MESSAGE_TYPE.
    fn supports(&self, _message_type: u8) -> bool {
        false
    }

    /// The system HELLO identified. None for an image file.
    fn machine(&self) -> Option<Machine> {
        None
    }

    /// The drive, for a copy to it from another drive. None for an image file.
    fn drive(&self) -> Option<&Drive> {
        None
    }

    /// Has the Disk Manager ROM write `pattern` to a track, without reading it
    /// back.
    fn write_pattern(&mut self, _track: &Track, _pattern: Pattern) -> io::Result<Written> {
        Err(io::ErrorKind::Unsupported.into())
    }

    /// Has the Disk Manager ROM read a track and compare it with `pattern`.
    fn verify_pattern(&mut self, _track: &Track, _pattern: Pattern) -> io::Result<Verified> {
        Err(io::ErrorKind::Unsupported.into())
    }

    /// Has the Disk Manager ROM write a track of blank sectors and read it
    /// back. `id` is the disk's, which only a Commodore disk's sectors have.
    fn format_track(&mut self, _track: &Track, _id: [u8; 2]) -> io::Result<()> {
        Err(io::ErrorKind::Unsupported.into())
    }

    /// Has the Disk Manager ROM copy a track to the same track in the drive `to`.
    fn copy_track(&mut self, _track: &Track, _to: &Drive) -> Result<Copied, CopyError> {
        Err(CopyError {
            destination: false,
            error: io::ErrorKind::Unsupported.into(),
        })
    }

    /// Sends a command to a drive with its own DOS and returns its reply, which
    /// the drive has `timeout` to send.
    fn drive_command(&mut self, _command: &[u8], _timeout: Duration) -> io::Result<Vec<u8>> {
        Err(io::ErrorKind::Unsupported.into())
    }
}

/// `Backend::write_sectors` for a disk without tracks. `write` has up to `max` sectors at a
/// time.
pub fn write_runs(
    max: u32,
    sectors: &BTreeMap<u64, &[u8]>,
    mut write: impl FnMut(u64, &[u8]) -> io::Result<()>,
) -> io::Result<()> {
    let max = max as usize;
    let mut runs: Vec<(u64, Vec<&[u8]>)> = Vec::new();
    for (&lba, &data) in sectors {
        match runs.last_mut() {
            Some((first, run)) if *first + run.len() as u64 == lba && run.len() < max => run.push(data),
            _ => runs.push((lba, vec![data])),
        }
    }
    runs.into_iter().try_for_each(|(lba, run)| write(lba, &run.concat()))
}

/// The data the Disk Manager ROM generates in WRITE_TEST_PATTERN and
/// VERIFY_TEST_PATTERN: xorshift32 from `seed`, which isn't 0, with `mask`
/// exclusive-ored into every long. The drive's generators set whether it
/// continues from one sector to the next or starts again.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Pattern {
    pub seed: u32,
    pub mask: u32,
}

/// The result of WRITE_TEST_PATTERN. Sectors are numbered as on the disk.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Written {
    pub unwritten: Vec<u32>,
    pub retries: u32,
}

/// The result of VERIFY_TEST_PATTERN. Sectors are numbered as on the disk.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Verified {
    pub unreadable: Vec<u32>,
    /// Sectors that were read and aren't the pattern.
    pub differs: Vec<u32>,
    pub retries: u32,
}

/// The result of COPY_TRACK. Sectors are numbered as on the disk.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Copied {
    /// Sectors that couldn't be read. They are zeros in the copy.
    pub unreadable: Vec<u32>,
    pub unwritten: Vec<u32>,
}

#[derive(Debug)]
pub struct CopyError {
    /// Whether the drive copied to failed, rather than the one copied from.
    pub destination: bool,
    pub error: io::Error,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Media {
    /// False when the drive detects that it has no disk.
    pub present: bool,
    pub write_protected: bool,
    /// The message of a drive with its own DOS that couldn't read the disk. It
    /// returns the same one for no disk and for an unformatted disk.
    pub unreadable: Option<String>,
}

/// A failure the caller acts on, inside the `io::Error` a backend returns.
#[derive(Clone, Debug, PartialEq)]
pub enum Fault {
    NoMedia,
    MediaChanged,
    WriteProtected,
    /// The DOS version of a Commodore disk isn't the one its drive writes to.
    DosVersion { disk: u8, required: u8 },
    /// An error about the disk in a drive, whose message starts with the drive's
    /// name.
    Disk(String),
    /// A drive with its own DOS found no disk it can read, with the drive's
    /// message.
    Unreadable(String),
    /// A drive with its own DOS stopped answering, and nothing else on its bus works
    /// until it's switched off and on, or it has been switched off. It ends a job, where a
    /// Drive failure can be one bad sector.
    Hung {
        /// The drive's name, for example `8`.
        drive: String,
        elapsed_ms: u16,
        /// Whether it's switched off.
        off: bool,
        /// The drive it was copying to or from. Either can be the one that has stopped,
        /// because it stops the other.
        other: Option<String>,
    },
    /// The drive failed during the command, with the protocol's status and
    /// drive-failure payload.
    Drive {
        /// The drive's name, for example `HD0` or `DF0`.
        drive: String,
        status: u8,
        ata: [u8; 3],
        /// For a READ, the sectors read before the one that failed.
        done: Option<u16>,
        elapsed_ms: u16,
        /// The message of a drive with its own DOS, for example
        /// `23,READ ERROR,18,00`. Otherwise empty.
        message: String,
        /// For a floppy READ or WRITE, the track's name and the number of the
        /// sector on it that failed. The sector is None when the drive writes
        /// an entire track at once.
        place: Option<(String, Option<u32>)>,
        write: bool,
    },
}

impl Fault {
    pub fn error(self) -> io::Error {
        io::Error::other(self)
    }

    pub fn of(e: &io::Error) -> Option<Fault> {
        e.get_ref()?.downcast_ref::<Fault>().cloned()
    }
}

impl std::fmt::Display for Fault {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        match self {
            Fault::NoMedia => write!(f, "no disk"),
            Fault::MediaChanged => write!(f, "disk swapped mid-command"),
            Fault::WriteProtected => write!(f, "write-protected"),
            Fault::DosVersion { disk, required } => write!(
                f,
                "write-protected. The disk's DOS version is {}, and writing requires version {}",
                dos_version(*disk),
                dos_version(*required)
            ),
            Fault::Disk(message) => write!(f, "{message}"),
            Fault::Unreadable(message) => write!(f, "disk missing or unreadable: {message}"),
            Fault::Hung { drive, elapsed_ms, off: true, .. } => {
                write!(f, "{drive}: {}", failed(DRIVE_ABSENT, *elapsed_ms))
            }
            Fault::Hung { drive, elapsed_ms, off: false, other } => {
                let unit = |name| crate::pipe::unit(name).0;
                let mut units = vec![unit(drive)];
                units.extend(other.as_deref().map(unit));
                units.sort_by_key(|u| u.parse::<u8>().ok());
                units.dedup();
                let s = if units.len() == 1 { "" } else { "s" };
                let units = units.join(" and ");
                write!(f, "{drive}: {}\nTurn drive{s} {units} off and on.", failed(DRIVE_TIMEOUT, *elapsed_ms))
            }
            Fault::Drive {
                drive,
                status,
                ata,
                done,
                elapsed_ms,
                message,
                place,
                write,
            } => {
                let after = after(*elapsed_ms);
                match place {
                    Some((track, Some(sector))) if *write => {
                        write!(f, "{drive}: track {track}: sector {sector} write failed {after}")?
                    }
                    Some((track, None)) => write!(f, "{drive}: track {track}: write failed {after}")?,
                    Some((track, Some(sector))) => {
                        write!(f, "{drive}: track {track}: sector {sector} unreadable {after}")?
                    }
                    None => {
                        write!(f, "{drive}: {}", failed(*status, *elapsed_ms))?;
                        if *status != DRIVE_TIMEOUT && ata[0] != 0 {
                            write!(
                                f,
                                ": ATA command {:#04x}, status {:#04x}, error {:#04x}",
                                ata[0], ata[1], ata[2]
                            )?;
                        }
                        match done {
                            Some(1) => write!(f, ", 1 sector read")?,
                            Some(n) => write!(f, ", {n} sectors read")?,
                            None => {}
                        }
                    }
                }
                if message.is_empty() { Ok(()) } else { write!(f, ": {message}") }
            }
        }
    }
}

impl std::error::Error for Fault {}

impl Fault {
    /// The failure, for a line that already identifies the drive and the track:
    /// `drive timeout after 5000 ms`.
    pub fn on_track(&self) -> String {
        match self {
            Fault::Drive {
                status, elapsed_ms, message, ..
            } => {
                let what = failed(*status, *elapsed_ms);
                if message.is_empty() { what } else { format!("{what}: {message}") }
            }
            _ => self.to_string(),
        }
    }
}

/// A DOS version, or its value when it isn't a letter or a digit.
fn dos_version(b: u8) -> String {
    if b.is_ascii_alphanumeric() { char::from(b).to_string() } else { format!("${b:02X}") }
}

/// A drive failure's status as messages display it, for example `drive
/// timeout`.
fn failure(status: u8) -> String {
    match status {
        DRIVE_TIMEOUT => "drive timeout".into(),
        DRIVE_ERROR => "drive error".into(),
        DRIVE_ABSENT => "drive not responding".into(),
        s => format!("drive failure {s:#04x}"),
    }
}

/// A drive failure, and how long it took when the drive answered.
fn failed(status: u8, elapsed_ms: u16) -> String {
    match status {
        DRIVE_ABSENT => failure(status),
        _ => format!("{} {}", failure(status), after(elapsed_ms)),
    }
}

/// `after 120 ms`, from a drive failure's ELAPSED_MS.
fn after(elapsed_ms: u16) -> String {
    if elapsed_ms == u16::MAX {
        "after 65 s or more".to_string()
    } else {
        format!("after {elapsed_ms} ms")
    }
}

/// Records why a backend can no longer be used.
#[derive(Default)]
pub struct Ended {
    reason: Mutex<Option<String>>,
    set: Condvar,
}

impl Ended {
    /// Records `reason` unless a reason is already recorded.
    pub fn set(&self, reason: String) {
        let mut r = self.reason.lock().unwrap();
        if r.is_none() {
            *r = Some(reason);
            self.set.notify_all();
        }
    }

    pub fn reason(&self) -> Option<String> {
        self.reason.lock().unwrap().clone()
    }

    /// Blocks until a reason is recorded and returns it.
    pub fn wait(&self) -> String {
        let r = self.reason.lock().unwrap();
        self.set
            .wait_while(r, |r| r.is_none())
            .unwrap()
            .clone()
            .unwrap()
    }
}

/// A disk image file on the PC.
pub struct FileBackend {
    file: File,
    path: String,
    /// The layout of an image of a floppy disk.
    layout: Option<Layout>,
    sector_size: usize,
    sectors: u64,
    /// Bytes before the disk's in the file.
    start: u64,
    /// The format of an image whose sectors aren't in the layout's order.
    reordered: Option<&'static image::Format>,
    /// The offset of the errors in an image that has one for each sector.
    errors: Option<u64>,
    ended: Arc<Ended>,
}

impl FileBackend {
    /// Fails with the message to display, which contains the file's path.
    pub fn open(path: &Path) -> Result<Self, String> {
        let name = path.display().to_string();
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(path)
            .map_err(|e| format!("{name}: {}", crate::text::os(&e)))?;
        let len = file.metadata().map_err(|e| format!("{name}: {}", crate::text::os(&e)))?.len();
        if len == 0 {
            return Err(format!("{name} is empty"));
        }
        let failed = |e: io::Error| format!("{name}: {}", crate::text::os(&e));
        let mut start = [0; TwoMg::HEADER];
        let two_mg = match len >= TwoMg::HEADER as u64 {
            true => {
                read_at(&file, &mut start, 0).map_err(failed)?;
                TwoMg::parse(&start).transpose().map_err(|why| format!("{name}: {why}"))?
            }
            false => None,
        };
        // A 2MG file's header has the start and the order of its disk.
        let (start, len) = match &two_mg {
            Some(h) if h.start + h.len <= len && h.len > 0 => (h.start, h.len),
            Some(_) => return Err(format!("{name}: is shorter than its header says")),
            None => (0, len),
        };
        // An Amiga disk's size identifies it whatever the extension.
        let format = match two_mg {
            Some(h) => Some(image::apple_order(h.prodos)),
            None => image::for_file(path),
        };
        let layout = format.and_then(|f| f.layout(len)).or_else(|| amiga::of_size(len));
        let (sector_size, sectors) = match &layout {
            Some(l) => (l.sector_size().expect("an image format's sectors are one size"), l.sectors()),
            None => (HARD_DISK_SECTOR, len / HARD_DISK_SECTOR as u64),
        };
        // A ProDOS disk of any other size is in blocks.
        let blocks = format.is_some_and(|f| !f.in_order()) && len % HARD_DISK_SECTOR as u64 == 0;
        if let (None, Some(f)) = (&layout, format.filter(|_| !blocks)) {
            return Err(format!("{name}: {}", f.size_required(&f.all_layouts())));
        }
        if layout.is_none() && len % HARD_DISK_SECTOR as u64 != 0 {
            if let Some(f) = image::for_size(len) {
                return Err(format!("{name}: {}", f.extension_required()));
            }
            return Err(format!("{name}: size is not a multiple of {HARD_DISK_SECTOR} bytes"));
        }
        let format = match format.filter(|f| layout.is_some() && two_mg.is_none() && f.holds(&apple::sixteen())) {
            Some(f) => Some(image::of_data(f, &std::fs::read(path).map_err(|e| format!("{name}: {}", crate::text::os(&e)))?)),
            None => format,
        };
        let errors = layout.as_ref().map(Layout::bytes).filter(|&end| end < len);
        Ok(Self {
            file,
            path: name,
            start,
            errors,
            reordered: format.filter(|f| layout.is_some() && !f.in_order()),
            layout,
            sector_size,
            sectors,
            ended: Arc::default(),
        })
    }
}

impl Backend for FileBackend {
    fn source(&self) -> String {
        self.path.clone()
    }

    fn sector_size(&self) -> usize {
        self.sector_size
    }

    fn sector_count(&self) -> u64 {
        self.sectors
    }

    fn max_sectors(&self) -> u32 {
        2048
    }

    fn layout(&self) -> Option<Layout> {
        self.layout.clone()
    }

    fn read(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()> {
        let Some(format) = self.reordered else { return read_at(&self.file, buf, self.start + lba * self.sector_size as u64) };
        for (n, sector) in (lba..).zip(buf.chunks_mut(self.sector_size)) {
            read_at(&self.file, sector, self.start + format.place(n) * self.sector_size as u64)?;
        }
        Ok(())
    }

    fn write(&mut self, lba: u64, buf: &[u8]) -> io::Result<()> {
        match self.reordered {
            None => write_at(&self.file, buf, self.start + lba * self.sector_size as u64)?,
            Some(format) => {
                for (n, sector) in (lba..).zip(buf.chunks(self.sector_size)) {
                    write_at(&self.file, sector, self.start + format.place(n) * self.sector_size as u64)?;
                }
            }
        }
        if let Some(errors) = self.errors {
            write_at(&self.file, &vec![image::NO_ERROR; buf.len() / self.sector_size], errors + lba)?;
        }
        self.file.sync_data()
    }

    fn ended(&self) -> Arc<Ended> {
        self.ended.clone()
    }
}

#[cfg(unix)]
pub(crate) fn read_at(file: &File, buf: &mut [u8], offset: u64) -> io::Result<()> {
    std::os::unix::fs::FileExt::read_exact_at(file, buf, offset)
}

#[cfg(unix)]
pub(crate) fn write_at(file: &File, buf: &[u8], offset: u64) -> io::Result<()> {
    std::os::unix::fs::FileExt::write_all_at(file, buf, offset)
}

#[cfg(windows)]
pub(crate) fn read_at(file: &File, mut buf: &mut [u8], mut offset: u64) -> io::Result<()> {
    use std::os::windows::fs::FileExt;
    while !buf.is_empty() {
        match file.seek_read(buf, offset)? {
            0 => return Err(io::ErrorKind::UnexpectedEof.into()),
            n => {
                buf = &mut buf[n..];
                offset += n as u64;
            }
        }
    }
    Ok(())
}

#[cfg(windows)]
pub(crate) fn write_at(file: &File, mut buf: &[u8], mut offset: u64) -> io::Result<()> {
    use std::os::windows::fs::FileExt;
    while !buf.is_empty() {
        match file.seek_write(buf, offset)? {
            0 => return Err(io::ErrorKind::WriteZero.into()),
            n => {
                buf = &buf[n..];
                offset += n as u64;
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn temp(name: &str, contents: &[u8]) -> PathBuf {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(name);
        std::fs::write(&path, contents).unwrap();
        path
    }

    #[test]
    fn file_backend_reads_and_writes_sectors() {
        let path = temp("rw.img", &[0u8; 4 * HARD_DISK_SECTOR]);
        let mut b = FileBackend::open(&path).unwrap();
        assert_eq!(b.sector_count(), 4);
        b.write(1, &[0xA5; 2 * HARD_DISK_SECTOR]).unwrap();
        let mut buf = [0u8; 3 * HARD_DISK_SECTOR];
        b.read(0, &mut buf).unwrap();
        assert!(buf[..HARD_DISK_SECTOR].iter().all(|&x| x == 0));
        assert!(buf[HARD_DISK_SECTOR..].iter().all(|&x| x == 0xA5));
        let file = std::fs::read(&path).unwrap();
        assert_eq!(file[HARD_DISK_SECTOR..3 * HARD_DISK_SECTOR], buf[HARD_DISK_SECTOR..]);
        assert!(file[3 * HARD_DISK_SECTOR..].iter().all(|&x| x == 0));
    }

    #[test]
    fn file_backend_rejects_partial_sector_image() {
        assert!(FileBackend::open(&temp("odd.img", &[0u8; 513])).is_err());
        assert!(FileBackend::open(&temp("empty.img", &[])).is_err());
    }
}

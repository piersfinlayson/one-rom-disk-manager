//! The DOSes whose disks the file commands support, and the filesystem on each partition.
//!
//! A DOS is a row of `table!` and a directory here. The row has its `Dos`, for what doesn't
//! depend on a volume, and its `Filesystem`, for a volume that is open. Neither trait has a
//! function with a default, so a DOS without one of them doesn't compile.
//!
//! A path is the list of names from the volume's root. Each filesystem
//! compares names by its own rules.

pub mod options;
pub mod pc;

use std::collections::{BTreeMap, HashSet};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::SystemTime;

use chrono::{DateTime, Local, NaiveDate, NaiveDateTime, TimeDelta, TimeZone};

use crate::backend::{Fault, Media};
use crate::disk::Disk;
use crate::layout::Layout;
use crate::stop;
use crate::volume::{Options, Volume as NewVolume};

use options::{Command, Fs, Opt, Typed};
use pc::{Incoming, PcFile, To, ToPc};

/// Each row is the name of a DOS's file attributes and its module, which has a `DOS` and an
/// `Attributes`.
macro_rules! table {
    ($($name:ident = $module:ident,)*) => {
        $(pub mod $module;)*

        /// A file's attributes in its directory entry.
        #[derive(Clone, Debug, PartialEq)]
        pub enum Attributes {
            $($name($module::Attributes),)*
        }

        impl Attributes {
            fn own(&self) -> &dyn FileAttributes {
                match self {
                    $(Self::$name(a) => a,)*
                }
            }
        }

        static TABLE: &[&dyn Dos] = &[$(&$module::DOS,)*];
    };
}

// A disk that no DOS finds is the first's. The others are asked before it, the last first.
table! {
    Amiga = ffs,
    Cbm = cbm,
    Apple = apple,
}

/// A track and sector.
pub type Place = (u16, u16);

/// A file or directory that can't be read because the disk is damaged.
#[derive(Clone, Debug)]
pub struct Damaged {
    /// The path of the damaged directory. None when it's the file that was asked for.
    pub directory: Option<Vec<String>>,
    /// Where on the disk, for example `block 880`.
    pub at: Option<String>,
}

impl std::fmt::Display for Damaged {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        let what = if self.directory.is_some() { "directory" } else { "file" };
        match &self.at {
            Some(at) => write!(f, "the {what} is damaged at {at}"),
            None => write!(f, "the {what} is damaged"),
        }
    }
}

impl std::error::Error for Damaged {}

impl Damaged {
    /// A file that is damaged.
    pub fn file(at: Option<String>) -> io::Error {
        io::Error::new(io::ErrorKind::InvalidData, Damaged { directory: None, at })
    }

    pub fn of(e: &io::Error) -> Option<&Damaged> {
        e.get_ref().and_then(|e| e.downcast_ref())
    }

    /// `e` as a failure to read the directory `path`. An error of another kind, or one that
    /// has its directory, is as it was.
    pub fn in_directory<'p>(path: &'p [&'p str]) -> impl Fn(io::Error) -> io::Error + 'p {
        move |e| match Damaged::of(&e) {
            Some(d @ Damaged { directory: None, .. }) => {
                let directory = Some(path.iter().map(|n| n.to_string()).collect());
                io::Error::new(io::ErrorKind::InvalidData, Damaged { directory, ..d.clone() })
            }
            _ => e,
        }
    }
}

/// An AmigaDOS date in local time: days since 1 January 1978, minutes into
/// the day and fiftieths of a second into the minute.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DateStamp {
    pub days: u32,
    pub minutes: u32,
    pub ticks: u32,
}

fn epoch() -> NaiveDateTime {
    NaiveDate::from_ymd_opt(1978, 1, 1)
        .unwrap()
        .and_hms_opt(0, 0, 0)
        .unwrap()
}

impl DateStamp {
    pub fn now() -> Self {
        Self::from_local(Local::now().naive_local())
    }

    pub fn from_local(t: NaiveDateTime) -> Self {
        let ms = (t - epoch()).num_milliseconds().max(0) as u64;
        Self {
            days: (ms / 86_400_000) as u32,
            minutes: (ms / 60_000 % 1440) as u32,
            ticks: (ms % 60_000 / 20) as u32,
        }
    }

    pub fn from_system_time(t: SystemTime) -> Self {
        Self::from_local(DateTime::<Local>::from(t).naive_local())
    }

    pub fn to_local(self) -> NaiveDateTime {
        epoch()
            + TimeDelta::days(self.days as i64)
            + TimeDelta::minutes(self.minutes as i64)
            + TimeDelta::milliseconds(self.ticks as i64 * 20)
    }

    pub fn to_system_time(self) -> Option<SystemTime> {
        Local
            .from_local_datetime(&self.to_local())
            .earliest()
            .map(SystemTime::from)
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Kind {
    File,
    Dir,
    SoftLink,
    /// To a directory if `dir` is set, or to a file.
    HardLink { dir: bool },
}

#[derive(Clone, Debug)]
pub struct Entry {
    pub name: String,
    pub kind: Kind,
    /// Bytes. A hard link to a file has its target's size. A Commodore
    /// directory has only blocks, so for its files this is the most they hold.
    pub size: u64,
    pub attributes: Attributes,
}

/// What the commands require of any file's attributes.
pub trait FileAttributes {
    /// The file's date. None for one without.
    fn date(&self) -> Option<DateStamp>;

    /// Why the file is changed only with `--force`, for example `locked`.
    fn protection(&self, change: Change) -> Option<&'static str>;

    /// Why a file has no contents to copy. None for one that can be copied.
    fn not_copied(&self) -> Option<Unusable>;

    /// Why `rm` doesn't delete a file. None for one that it does.
    fn not_deleted(&self) -> Option<Unusable>;
}

impl Attributes {
    pub fn date(&self) -> Option<DateStamp> {
        self.own().date()
    }
}

impl Entry {
    pub fn protection(&self, change: Change) -> Option<&'static str> {
        self.attributes.own().protection(change)
    }

    pub fn not_copied(&self) -> Option<Unusable> {
        if self.kind == Kind::Dir { None } else { self.attributes.own().not_copied() }
    }

    pub fn not_deleted(&self) -> Option<Unusable> {
        self.attributes.own().not_deleted()
    }
}

#[derive(Clone, Copy, PartialEq)]
pub enum Change {
    Replace,
    Delete,
}

/// Why a command can't use a file.
#[derive(Clone, Copy)]
pub struct Unusable {
    /// For one of several files, which is left out.
    pub skipped: &'static str,
    /// For the only file. It follows the file's name.
    pub error: &'static str,
    /// Whether `read-disk` copies it.
    pub in_image: bool,
}

pub struct Volume {
    pub name: String,
    /// Whether a path can start with the name. Otherwise it starts with the partition's.
    pub starts_path: bool,
    /// None for the one that the partition table has.
    pub filesystem: Option<String>,
    pub id: Option<String>,
    pub block_size: u32,
    /// What `info` counts free space in.
    pub unit: Unit,
}

#[derive(Clone, Copy, PartialEq)]
pub enum Unit {
    Bytes,
    Blocks,
    Sectors,
}

/// The files a listing has.
#[derive(Clone, Copy)]
pub enum Only<'a> {
    All,
    Name(&'a str),
    Pattern(&'a str),
}

/// How directories are created.
pub enum Directories {
    /// By `mkdir`, `put -r` and `cp -r`.
    Any,
    /// Only by `mkdir`, because each has a size that the user chooses.
    Sized {
        /// What to do about one that isn't there.
        create: &'static str,
        /// The error for a file moved to another directory.
        mv: &'static str,
    },
    /// The disk can't have any.
    None {
        error: String,
        /// Whether the error of `put -r` is about a directory on the PC even when the
        /// one to copy to doesn't exist.
        on_pc: bool,
    },
}

/// What doesn't change while a volume is open.
pub struct Rules {
    /// The DOS whose names and text it has. A file copied to a volume with another is
    /// changed by `adopt`.
    pub form: &'static str,
    /// Whether the order of a directory's files is part of what is on the disk.
    pub keeps_order: bool,
    pub directories: Directories,
}

/// An error, and the path of the file it is about.
pub type PathError = (Vec<String>, io::Error);

/// Why a path as it was typed isn't one on the disk.
pub enum WrongPath {
    AboveRoot,
    /// The disk can't have the name `typed`, which is in the directory `dir`.
    Name { dir: Vec<String>, typed: String, error: io::Error },
    At { path: Vec<String>, error: io::Error },
}

impl WrongPath {
    /// From an error of `on_disk`.
    pub fn new(dir: &[String], typed: &str, error: io::Error) -> Self {
        let dir = dir.to_vec();
        match error.kind() {
            io::ErrorKind::InvalidInput => Self::Name { dir, typed: typed.to_string(), error },
            _ => Self::At { path: dir, error },
        }
    }
}

/// The names in `typed`, a path from the directory `from`, for a disk with a `/` between
/// names. Each `/` that doesn't separate two names goes up a level.
pub fn split(from: &[&str], typed: &str) -> Result<Vec<String>, WrongPath> {
    let mut path: Vec<String> = from.iter().map(|n| n.to_string()).collect();
    let up = typed.len() - typed.trim_start_matches('/').len();
    let mut rest = &typed[up..];
    if let Some(r) = rest.strip_suffix('/') {
        rest = r;
    }
    for _ in 0..up {
        path.pop().ok_or(WrongPath::AboveRoot)?;
    }
    if !rest.is_empty() {
        for name in rest.split('/') {
            if name.is_empty() {
                path.pop().ok_or(WrongPath::AboveRoot)?;
            } else {
                path.push(name.to_string());
            }
        }
    }
    Ok(path)
}

/// An error whose message doesn't have the path of the file or directory it is about.
#[derive(Debug)]
pub struct WithoutPath(pub io::Error);

impl WithoutPath {
    /// `e` as one, but for an error that never has a path.
    pub fn wrap(e: io::Error) -> io::Error {
        match Fault::of(&e).is_some() || e.kind() == io::ErrorKind::NotConnected {
            true => e,
            false => io::Error::new(e.kind(), Self(e)),
        }
    }
}

/// An error about the contents that a new file is written from.
#[derive(Debug)]
pub struct SourceError(pub &'static str);

/// An error with what to do about it, for the command that a user typed for one directory.
#[derive(Debug)]
pub struct WithAdvice(pub String, pub &'static str);

macro_rules! displayed {
    ($($name:ident: $shown:tt,)*) => {
        $(
            impl std::fmt::Display for $name {
                fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                    std::fmt::Display::fmt(&self.$shown, f)
                }
            }

            impl std::error::Error for $name {}
        )*
    };
}

displayed! {
    WithoutPath: 0,
    SourceError: 0,
    WithAdvice: 0,
}

/// A filesystem on one partition.
///
/// Errors are `io::Error` with a kind the commands act on and a message to
/// display. A change that fails or is stopped leaves the volume valid.
pub trait Filesystem {
    fn volume(&mut self) -> io::Result<Volume>;

    fn rules(&self) -> Rules;

    /// Reads the entire map of free space.
    fn free_blocks(&mut self) -> io::Result<u64>;

    fn stat(&mut self, path: &[&str]) -> io::Result<Entry>;

    /// The files in a directory, in the order the disk's own system lists them.
    fn list(&mut self, dir: &[&str]) -> io::Result<Vec<Entry>>;

    /// For `rm`: while `on`, a directory's chain that loops is ended where it comes round, so that
    /// the directory can be deleted. A reader stops there, so nothing is lost.
    fn end_loops(&mut self, on: bool);

    /// A number that is the same for two paths only when they are one directory. A damaged
    /// disk can have a directory inside itself.
    fn directory_id(&mut self, dir: &[&str]) -> io::Result<u32>;

    /// The lines the disk's own system displays for a directory, or for some of its files.
    /// `typed` is the path as it was typed, and `today` the date of the machine it is on.
    fn listing(&mut self, dir: &[&str], only: Only, typed: &str, today: NaiveDate) -> io::Result<Vec<String>>;

    /// A name on the disk as messages display it.
    fn shown(&self, name: &str) -> String;

    /// Whether two names in a path are the same file's.
    fn is_same(&self, a: &str, b: &str) -> bool;

    /// Whether `typed` is the volume called `name`, but for its case.
    fn is_volume(&self, name: &str, typed: &str) -> bool;

    /// The path that `typed` is from the directory `from`.
    fn path(&mut self, from: &[&str], typed: &str) -> Result<Vec<String>, WrongPath>;

    /// None for a filesystem whose names can contain `*` and `?`.
    fn patterns(&mut self) -> Option<&mut dyn Patterns>;

    /// The name in the directory `dir` for one as it was typed: a file's own if
    /// there is one, or that of a new file.
    fn on_disk(&mut self, dir: &[&str], typed: &str) -> io::Result<String>;

    /// The path that the soft link at `path` leads to. None for anything but a soft link.
    /// Fails for one that leads to another disk, or to nothing.
    fn follow(&mut self, path: &[&str]) -> io::Result<Option<Vec<String>>>;

    /// Writes the file's contents to `to`. A hard link is followed. A GEOS
    /// file's are a Convert file, the form with every part of it.
    fn read(&mut self, file: &[&str], to: &mut dyn Write) -> io::Result<()>;

    /// Creates the file from `size` bytes of `from`, replacing a file of the
    /// same name.
    fn create(
        &mut self,
        file: &[&str],
        size: u64,
        from: &mut dyn Read,
        attributes: &Attributes,
    ) -> io::Result<()>;

    fn mkdir(&mut self, dir: &[&str], attributes: &Attributes) -> io::Result<()>;

    /// Deletes a file or an empty directory.
    fn delete(&mut self, path: &[&str]) -> io::Result<()>;

    /// Moves `from` to `to`, replacing a file at `to`.
    fn rename(&mut self, from: &[&str], to: &[&str]) -> io::Result<()>;

    /// Deletes unclosed files and recovers the space, for a DOS that has `validate`.
    fn validate(&mut self) -> Result<(), PathError>;

    /// The attributes of a new directory. An error with the kind `Unsupported` is about the
    /// disk.
    fn new_directory(&self, options: &Typed) -> io::Result<Attributes>;

    /// A file or directory from a disk with another DOS, as it is to be on this one.
    fn adopt(&self, contents: Vec<u8>, attributes: &Attributes) -> (Vec<u8>, Attributes);

    /// The name of the PC directory for a directory.
    fn pc_directory(&self, name: &str) -> String;

    /// The PC file for a file. None if this command has already written it. `taken` has the
    /// files that it has. An error for a file whose name the user chose is about `e`.
    fn to_pc(&self, e: &Entry, to: To, options: &Typed, taken: &mut HashSet<PathBuf>) -> Result<Option<PcFile>, String>;

    /// The conversion of a file to PC text, if `options` has it. Fails for one that isn't text.
    fn text(&self, e: &Entry, options: &Typed) -> Result<Option<ToPc>, String>;

    /// The form on the disk of the PC file at `path`, called `name`.
    fn incoming(&self, path: &Path, name: &str, date: DateStamp, options: &Typed) -> Result<Incoming, String>;
}

/// The files that a pattern selects.
pub trait Patterns {
    /// The directory of a path that ends in a pattern, and the start of the pattern in
    /// `typed`. None for any other path.
    fn pattern(&mut self, from: &[&str], typed: &str) -> Result<Option<(Vec<String>, usize)>, WrongPath>;

    fn select(&mut self, dir: &[&str], pattern: &str) -> io::Result<Vec<Entry>>;

    /// Deletes files and empty directories of one directory.
    fn delete_all(&mut self, paths: &[Vec<&str>]) -> Result<(), PathError>;
}

/// Opens the filesystem of a partition.
pub type Open = Arc<dyn Fn(Device) -> io::Result<Box<dyn Filesystem>>>;

/// A partition of a disk, or a disk without any.
#[derive(Clone)]
pub struct Partition {
    pub name: String,
    pub bootable: bool,
    pub first_byte: u64,
    pub bytes: u64,
    pub block_size: u32,
    /// Blocks at its start before the filesystem's own.
    pub reserved: u32,
    /// Its filesystem as the partition table has it.
    pub filesystem: String,
    pub open: Open,
}

impl Partition {
    /// A disk without partitions. `info` displays `filesystem` when it doesn't open.
    pub fn whole(disk: &Disk, name: String, filesystem: &str, open: Open) -> Self {
        let sector = disk.sector_size() as u64;
        Self {
            name,
            bootable: false,
            first_byte: 0,
            bytes: disk.size() / sector * sector,
            block_size: sector as u32,
            reserved: 0,
            filesystem: filesystem.to_string(),
            open,
        }
    }
}

/// A DOS's volumes on a disk.
pub enum Found {
    Volumes {
        /// The partition table, as `info` displays it.
        table: Option<String>,
        partitions: Vec<Partition>,
    },
    /// The disk can be changed for one with a volume. This is the reason it has none.
    NoVolume(String),
    /// The disk is this DOS's and can't be used.
    Unusable(String),
}

/// Text that each DOS has a part of.
#[derive(Clone, Copy, PartialEq)]
pub enum Help {
    /// Patterns in a path, for a command that uses every file or the first.
    Pattern { place: In, first: bool },
    Ls(In),
    Get(In),
    Put,
    /// What follows every DOS's part of `Put`.
    PutNotes,
    /// The start of a path on an image of a floppy disk.
    Image,
    /// What a value of `--fs` requires.
    Fs,
    /// The default of `--fs`.
    FsDefault,
    Example(Example),
}

/// Where help is displayed. A shell on the PC replaces a pattern that isn't in quotes.
#[derive(Clone, Copy, PartialEq)]
pub enum In {
    CommandLine,
    Shell,
}

/// A path in the help of an argument.
#[derive(Clone, Copy, PartialEq)]
pub enum Example {
    Directory,
    NewDirectory,
    File,
    Text,
    From,
    To,
    /// On another drive.
    ToDrive,
}

/// A command that only some DOSes' disks support.
pub struct OwnCommand {
    pub name: &'static str,
    pub about: &'static str,
}

/// A DOS, for what doesn't depend on an open volume.
pub trait Dos: Sync {
    /// Its disks in an error, for example `a CBM DOS disk`.
    fn disks(&self) -> &'static str;

    /// None for help that it has nothing to add to.
    fn help(&self, help: Help) -> Option<String>;

    /// The options of a command that only its disks support.
    fn options(&self, command: Command) -> Vec<Opt>;

    /// The commands that only its disks support.
    fn commands(&self) -> &'static [OwnCommand];

    /// The values of `--fs` for its disks.
    fn values(&self) -> &'static [Fs];

    /// The error for one of `values` with a disk of the DOS `disk`.
    fn wrong_value(&self, value: Fs, disk: &dyn Dos) -> String;

    /// Whether floppy disks with `layout` have it.
    fn has(&self, layout: &Layout) -> bool;

    /// The name of the disk's drive, or of its image, in messages.
    fn name(&self, disk: &Disk) -> String;

    /// The start of a path on the disk, for example `8:`.
    fn start(&self, partitions: &[Partition]) -> String;

    /// Its volumes on a disk. None for a disk that isn't its own. `disk` can be any without a
    /// layout.
    fn find(&self, disk: &Arc<Disk>, media: &Media) -> io::Result<Option<Found>>;

    /// The error for a floppy disk that `find` finds nothing on.
    fn not_found(&self) -> &'static str;

    /// None for a DOS that the copy of an entire disk doesn't depend on.
    fn medium(&self) -> Option<&dyn Medium>;

    /// Checks `--name` and `--id` before connecting, when `drive` identifies the DOS.
    fn check(&self, options: &Options, drive: Option<&str>) -> Result<(), String>;

    /// The volume that `format` writes to a disk with `layout`, or to one of blocks.
    fn new_volume(&self, layout: Option<&Layout>, options: &Options) -> Result<NewVolume, String>;

    /// Whether `format` writes one of its volumes to a disk without a layout, by the kind of
    /// drive or image file.
    /// Fails for what a disk of blocks can't be formatted with.
    fn check_blocks(&self, options: &Options, own: &Typed, quick: bool) -> Result<(), String>;

    fn formats(&self, disk: &Disk, image: Option<&Path>) -> bool;

    /// Formats a disk without a layout. Returns false if the user declined.
    fn format_blocks(&self, disk: &Arc<Disk>, options: &Options, own: &Typed, quick: bool, yes: bool) -> Result<bool, String>;
}

/// What the commands that copy, format and test an entire disk require to know about its DOS.
pub trait Medium: Sync {
    /// The disk's name from its header. None when the volume has to be opened for it.
    fn volume_name(&self, disk: &Disk, l: &Layout) -> Option<Option<String>>;

    /// The sector with the name and ID that a drive's own DOS identifies the disk by.
    fn header(&self, l: &Layout) -> Option<u64>;

    /// The contents of that sector, which can be in another place on the disk itself.
    fn read_header(&self, disk: &Disk, l: &Layout) -> Option<io::Result<Vec<u8>>>;

    /// A sector that can be written back unchanged, to find out if the disk is
    /// write-protected.
    fn rewritten(&self, l: &Layout) -> Option<u64>;

    /// The first track that a copy writes. Those before it have the drive's own data.
    fn first_track(&self, l: &Layout) -> u16;

    /// The free sectors of a disk whose format doesn't write them.
    fn unwritten(&self, disk: &Arc<Disk>, l: &Layout) -> HashSet<Place>;

    /// None for a disk that doesn't have a list of its bad blocks.
    fn bad_blocks(&self, disk: &Arc<Disk>, l: &Layout) -> io::Result<Option<Box<dyn BadBlocks>>>;

    /// The volume to format a disk with before a copy is written over it, from the copy's
    /// header sector.
    fn for_copy(&self, l: &Layout, header: &[u8]) -> Option<NewVolume>;
}

/// A disk's own list of its bad blocks.
pub trait BadBlocks {
    fn bad_blocks(&self) -> io::Result<Vec<Place>>;
    fn bad_block_list(&self) -> io::Result<(Vec<Place>, HashSet<Place>)>;
    fn are_unused(&self, blocks: &[Place]) -> io::Result<bool>;
    fn used(&self, blocks: &[Place]) -> io::Result<Vec<Place>>;
    fn with_data(&self, blocks: &[Place]) -> io::Result<Vec<Place>>;
    fn mark_used(&mut self, blocks: &[Place]) -> io::Result<()>;
    fn first_sector(&self) -> io::Result<Vec<u8>>;
    fn set_places(&mut self, new: &[u8]) -> io::Result<()>;
    fn keep_first_sector(&mut self, own: Vec<u8>) -> io::Result<()>;
}

/// The DOS of floppy disks with `layout`. None for a disk the client can only copy.
pub fn of(layout: &Layout) -> Option<&'static dyn Dos> {
    TABLE.iter().copied().find(|d| d.has(layout))
}

pub fn all() -> impl DoubleEndedIterator<Item = &'static dyn Dos> {
    TABLE.iter().copied()
}

/// The volumes on a disk, and their DOS.
pub fn find(disk: &Arc<Disk>, media: &Media) -> io::Result<Option<(Option<&'static dyn Dos>, Found)>> {
    let own = disk.layout().and_then(|l| of(&l));
    for dos in all().rev().filter(|d| own.is_none_or(|own| std::ptr::addr_eq(own, *d))) {
        if let Some(found) = dos.find(disk, media)? {
            return Ok(Some((Some(dos), found)));
        }
    }
    if own.is_none() && disk.floppy().is_none() {
        return Ok(None);
    }
    let why = own.map_or("unknown filesystem type", |dos| dos.not_found());
    Ok(Some((own, Found::NoVolume(format!("{}: {why}", disk.source())))))
}

/// Each DOS's part of `help`.
pub fn help(help: Help) -> Vec<String> {
    all().filter_map(|d| d.help(help)).collect()
}

/// `text`, with a path of each DOS and then those of `more` in the place of `{}`.
pub fn example(text: &str, example: Example, more: &[&str]) -> String {
    let mut paths: Vec<String> = all().filter_map(|d| d.help(Help::Example(example))).collect();
    paths.extend(more.iter().map(|p| p.to_string()));
    text.replace("{}", &list(&paths))
}

/// `a, b or c`.
pub fn list(items: &[String]) -> String {
    match items {
        [first @ .., last] if !first.is_empty() => format!("{} or {last}", first.join(", ")),
        _ => items.concat(),
    }
}

fn owner(command: &str) -> Option<(&'static dyn Dos, &'static OwnCommand)> {
    all().find_map(|d| d.commands().iter().find(|c| c.name == command).map(|c| (d, c)))
}

/// The first line of the help of a command that only some disks support.
pub fn about(command: &str) -> &'static str {
    owner(command).expect("a DOS has the command").1.about
}

/// Fails for a disk that doesn't support `command`.
pub fn check_command(command: &str, dos: Option<&'static dyn Dos>) -> Result<(), String> {
    match dos.is_some_and(|d| d.commands().iter().any(|c| c.name == command)) {
        true => Ok(()),
        false => Err(format!("{command} requires {}", owner(command).expect("a DOS has the command").0.disks())),
    }
}

/// Block access to one partition of a disk.
#[derive(Clone)]
pub struct Device {
    disk: Arc<Disk>,
    first: u64,
    blocks: u64,
    block_size: usize,
    /// Blocks at the start of the partition before the filesystem's own.
    pub reserved: u32,
    /// The partition's device name, such as `DH0`. Empty for a disk without one.
    pub name: String,
}

impl Device {
    pub fn new(disk: Arc<Disk>, first: u64, bytes: u64, block_size: usize, reserved: u32) -> Self {
        Self {
            disk,
            first,
            blocks: bytes / block_size as u64,
            block_size,
            reserved,
            name: String::new(),
        }
    }

    /// Whether the disk is an image file, which has no drive.
    pub fn is_image(&self) -> bool {
        self.disk.drive().is_none()
    }

    pub fn blocks(&self) -> u64 {
        self.blocks
    }

    pub fn block_size(&self) -> usize {
        self.block_size
    }

    fn check(&self, block: u32, count: usize) -> io::Result<u64> {
        if block as u64 + count as u64 > self.blocks {
            return Err(Damaged::file(Some(format!("block {block}"))));
        }
        Ok(self.first + block as u64 * self.block_size as u64)
    }

    pub fn read(&self, block: u32, count: usize) -> io::Result<Vec<u8>> {
        let at = self.check(block, count)?;
        self.disk.read(at, count * self.block_size)
    }

    /// `Disk::compare`, for the first sector of a block. The first ones of the map of free blocks
    /// and of the directory differ between disks, and both are written after a file is.
    pub fn compare(&self, block: u32) {
        if let Ok(at) = self.check(block, 1) {
            self.disk.compare(at / self.disk.sector_size() as u64);
        }
    }

    /// `Disk::read_ahead`, for blocks of one sector.
    pub fn read_ahead(&self, next: u32, blocks: impl Iterator<Item = u32>) -> io::Result<()> {
        let sector = |block: u32| self.first / self.block_size as u64 + block as u64;
        self.disk.read_ahead(sector(next), blocks.map(sector))
    }

    /// Writes `data`, a whole number of blocks, from `block`.
    pub fn write(&self, block: u32, data: &[u8]) -> io::Result<()> {
        let at = self.check(block, data.len() / self.block_size)?;
        self.disk.write(at, data)
    }

    /// Writes blocks by number, in any order. After an error any of them can have been written.
    pub fn write_blocks(&self, blocks: &BTreeMap<u32, Vec<u8>>) -> io::Result<()> {
        let size = self.disk.sector_size();
        let mut sectors = BTreeMap::new();
        for (&block, data) in blocks {
            let first = self.check(block, 1)? / size as u64;
            sectors.extend((first..).zip(data.chunks(size)));
        }
        self.disk.write_sectors(&sectors)
    }
}

/// Writes the blocks of a new file or directory, which nothing on the disk has the place of yet,
/// in any order. The blocks on a floppy disk's track are written together, when a block on
/// another track follows them.
pub struct NewBlocks<'a> {
    dev: &'a Device,
    layout: Option<Layout>,
    held: BTreeMap<u32, Vec<u8>>,
    /// The track of the last block, by its place in the layout. None on a disk without tracks.
    track: Option<usize>,
    one_by_one: bool,
}

/// The most blocks held for a disk without tracks.
const MOST_HELD: usize = 128;

impl<'a> NewBlocks<'a> {
    pub fn new(dev: &'a Device) -> Self {
        Self { dev, layout: dev.disk.layout(), held: BTreeMap::new(), track: None, one_by_one: false }
    }

    /// The same, but each block of the file is written when it's added.
    pub fn one_by_one(dev: &'a Device) -> Self {
        Self { one_by_one: true, ..Self::new(dev) }
    }

    fn track_of(&self, block: u32) -> Option<usize> {
        let sector = (self.dev.first + block as u64 * self.dev.block_size as u64) / self.dev.disk.sector_size() as u64;
        Some(self.layout.as_ref()?.tracks().partition_point(|t| t.first + t.sectors as u64 <= sector))
    }

    /// Holds a block until others on its track are written, or until `finish`.
    pub fn hold(&mut self, block: u32, data: Vec<u8>) {
        self.held.insert(block, data);
    }

    /// Adds the file's next block.
    pub fn add(&mut self, block: u32, data: Vec<u8>) -> io::Result<()> {
        if self.one_by_one {
            return self.write(&BTreeMap::from([(block, data)]));
        }
        let track = self.track_of(block);
        if track != self.track || (track.is_none() && self.held.len() >= MOST_HELD) {
            let last = self.track;
            let (now, later) = std::mem::take(&mut self.held).into_iter().partition(|(b, _)| self.track_of(*b) == last);
            self.held = later;
            self.write(&now)?;
            self.track = track;
        }
        self.hold(block, data);
        Ok(())
    }

    /// Writes what is still held.
    pub fn finish(self) -> io::Result<()> {
        self.write(&self.held)
    }

    fn write(&self, blocks: &BTreeMap<u32, Vec<u8>>) -> io::Result<()> {
        if blocks.is_empty() {
            return Ok(());
        }
        stop::check()?;
        self.dev.write_blocks(blocks)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn date_stamp_round_trips() {
        let t = NaiveDate::from_ymd_opt(2026, 12, 9)
            .unwrap()
            .and_hms_milli_opt(7, 5, 53, 340)
            .unwrap();
        let d = DateStamp::from_local(t);
        assert_eq!(d.days, 17874);
        assert_eq!(d.minutes, 7 * 60 + 5);
        assert_eq!(d.ticks, 53 * 50 + 17);
        assert_eq!(d.to_local(), t);
    }
}

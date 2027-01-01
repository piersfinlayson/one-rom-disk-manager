//! The row of the Apple II's DOSes, DOS 3.3 and ProDOS, in the table of DOSes.

use std::collections::HashSet;
use std::io;
use std::path::Path;
use std::sync::Arc;

use clap::{Arg, ArgAction};

use super::{Dos as Which, dos_of, dos33, prodos, volume};
use crate::backend::{Fault, Media};
use crate::blocks::is_blocks;
use crate::codes::FORMAT_TRACK;
use crate::disk::Disk;
use crate::drive;
use crate::floppy;
use crate::fs::options::{Command, Fs, Opt, Typed};
use crate::fs::{BadBlocks, Device, Dos, Filesystem, Found, Help, Medium, OwnCommand, Partition, Place};
use crate::image;
use crate::layout::{Layout, apple};
use crate::volume::{Options, Volume};

pub struct AppleDos;

pub static DOS: AppleDos = AppleDos;

const DISKS: &str = "an Apple II disk";

const GET: &str = "\
Files copied from an Apple II disk have these extensions:
  .txt    TXT files
  .bas    BAS files
  .bin    BIN files, with the load address in the name, for example LOGO_0x2000.bin
  Others  The file type, for example .sys or .0xf1

Files with unsupported characters in the name are saved as AppleSingle files (.as).";

const PUT: &str = "\
Use these extensions for files to be copied to an Apple II disk:
  .txt    TXT files
  .bas    BAS files
  .bin    BIN files, with the load address in the name, for example LOGO_0x2000.bin
  Others  The file type, for example .sys or .0xf1

AppleSingle files (.as) are restored with their original name and type.";

pub const PRODOS: Fs = Fs("prodos");
pub const DOS33: Fs = Fs("dos33");

/// A load address, for example `0x2000` or `$2000`.
fn address(s: &str) -> Result<u16, String> {
    let hex = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")).or_else(|| s.strip_prefix('$'));
    let n = hex.map_or_else(|| s.parse().ok(), |h| u16::from_str_radix(h, 16).ok());
    n.ok_or_else(|| "must be an address from 0x0000 to 0xFFFF".into())
}

/// Whether the disk is of a kind that only ProDOS has: in a drive a card controls, or an
/// image of one.
fn has_blocks(disk: &Disk) -> bool {
    match disk.drive() {
        Some(d) => d.is_block(),
        None => image::has_blocks(Path::new(disk.source())),
    }
}

fn open(disk: &Disk, dos: Which, dev: Device) -> io::Result<Box<dyn Filesystem>> {
    if dos == Which::ProDos {
        return Ok(Box::new(prodos::open(dev)?));
    }
    let id = disk.sector_id()?;
    let volume = id.map(|id| id[1]).filter(|&v| v != 0).unwrap_or(apple::VOLUME);
    Ok(Box::new(dos33::open(dev, volume)?))
}

impl Dos for AppleDos {
    fn disks(&self) -> &'static str {
        DISKS
    }

    fn help(&self, help: Help) -> Option<String> {
        match help {
            Help::Get(_) => Some(GET.into()),
            Help::Put => Some(PUT.into()),
            Help::FsDefault => Some("prodos on an Apple II".into()),
            _ => None,
        }
    }

    fn options(&self, command: Command) -> Vec<Opt> {
        let flag = |id: &'static str, long: &'static str, help: &'static str| {
            Opt::new(Arg::new(id).long(long).action(ArgAction::SetTrue).help(help))
        };
        match command {
            Command::Get | Command::Type => vec![flag("to_ascii", "to-ascii", "Convert the file's contents to ASCII")],
            Command::Put => vec![
                Opt {
                    arg: flag("to_apple", "to-apple", "Convert the file's contents from ASCII to Apple II text").arg.conflicts_with("to_petscii"),
                    ..flag("to_apple", "to-apple", "")
                },
                Opt::new(
                    Arg::new("address")
                        .long("address")
                        .value_name("ADDRESS")
                        .value_parser(address)
                        .help("Load address of a binary program [default: from the PC file's name]"),
                ),
            ],
            _ => Vec::new(),
        }
    }

    fn commands(&self) -> &'static [OwnCommand] {
        &[]
    }

    fn values(&self) -> &'static [Fs] {
        &[PRODOS, DOS33]
    }

    fn wrong_value(&self, value: Fs, _: &dyn Dos) -> String {
        format!("--fs {} requires {DISKS}", value.0)
    }

    fn has(&self, layout: &Layout) -> bool {
        matches!(layout.kind, apple::SIXTEEN | apple::THIRTEEN)
    }

    fn name(&self, disk: &Disk) -> String {
        disk.source().to_string()
    }

    fn start(&self, partitions: &[Partition]) -> String {
        format!("{}:", partitions.first().map_or("S6D1", |p| &p.name))
    }

    fn find(&self, disk: &Arc<Disk>, _: &Media) -> io::Result<Option<Found>> {
        let own = disk.layout().is_some_and(|l| self.has(&l));
        if !own && (disk.layout().is_some() || disk.floppy().is_some()) {
            return Ok(None);
        }
        let dos = match dos_of(disk) {
            Ok(Some(dos)) => dos,
            Err(e) if own && matches!(Fault::of(&e), Some(Fault::Drive { .. })) => {
                return Ok(Some(Found::NoVolume(format!("{}: disk missing or unreadable", self.name(disk)))));
            }
            Err(e) if own => return Err(e),
            Ok(None) if !own && has_blocks(disk) => {
                return Ok(Some(Found::Unusable(format!("{}: unknown filesystem type", disk.source()))));
            }
            // Another DOS's, or a disk that is too small.
            _ => return Ok(None),
        };
        let name = disk.drive().map_or_else(|| "S6D1".into(), |d| d.name);
        let same = disk.clone();
        let whole = Partition::whole(disk, name, dos.name(), Arc::new(move |dev| open(&same, dos, dev)));
        Ok(Some(Found::Volumes { table: None, partitions: vec![whole] }))
    }

    fn not_found(&self) -> &'static str {
        "unknown filesystem type"
    }

    fn medium(&self) -> Option<&dyn Medium> {
        Some(self)
    }

    fn check(&self, _: &Options, _: Option<&str>) -> Result<(), String> {
        Ok(())
    }

    fn new_volume(&self, layout: Option<&Layout>, o: &Options) -> Result<Volume, String> {
        let is_13 = layout.is_some_and(|l| l.kind == apple::THIRTEEN);
        volume::empty(self, is_13, o).map(volume::new)
    }

    fn formats(&self, disk: &Disk, image: Option<&Path>) -> bool {
        is_blocks(disk) || image.is_some_and(image::has_blocks)
    }

    fn check_blocks(&self, o: &Options, own: &Typed, quick: bool) -> Result<(), String> {
        if quick {
            return Err("--quick requires a floppy disk".into());
        }
        own.check(Some(self))?;
        if o.fs == Some(DOS33) {
            return Err("--fs dos33 requires a 5.25 inch disk".into());
        }
        if o.single_sided {
            return Err(drive::single_sided_required());
        }
        volume::empty(self, false, o).map(drop)
    }

    /// Writes an empty ProDOS volume to a 3.5 inch or a hard disk, or an image of one.
    fn format_blocks(&self, disk: &Arc<Disk>, o: &Options, own: &Typed, quick: bool, yes: bool) -> Result<bool, String> {
        self.check_blocks(o, own, quick)?;
        let empty = volume::empty(self, false, o)?;
        floppy::format_blocks(disk, &volume::new(empty.clone()), yes, || volume::write_blocks(disk, &empty))
    }
}

impl Medium for AppleDos {
    fn volume_name(&self, _: &Disk, _: &Layout) -> Option<Option<String>> {
        None
    }

    fn header(&self, _: &Layout) -> Option<u64> {
        None
    }

    fn read_header(&self, _: &Disk, _: &Layout) -> Option<io::Result<Vec<u8>>> {
        None
    }

    fn rewritten(&self, _: &Layout) -> Option<u64> {
        None
    }

    fn first_track(&self, _: &Layout) -> u16 {
        0
    }

    fn unwritten(&self, disk: &Arc<Disk>, l: &Layout) -> HashSet<Place> {
        if l.kind != apple::THIRTEEN || !disk.supports(FORMAT_TRACK) {
            return HashSet::new();
        }
        let dev = Device::new(disk.clone(), 0, l.bytes(), disk.sector_size(), 0);
        dos33::may_have_no_data(dev).ok().flatten().unwrap_or_default()
    }

    fn bad_blocks(&self, _: &Arc<Disk>, _: &Layout) -> io::Result<Option<Box<dyn BadBlocks>>> {
        Ok(None)
    }

    fn for_copy(&self, _: &Layout, _: &[u8]) -> Option<Volume> {
        None
    }
}

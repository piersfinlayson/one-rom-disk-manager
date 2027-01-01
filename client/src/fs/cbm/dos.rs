//! CBM DOS's row in the table of DOSes.

use std::collections::HashSet;
use std::io;
use std::path::Path;
use std::sync::Arc;

use clap::builder::EnumValueParser;
use clap::{Arg, ArgAction, value_parser};

use super::pc::PlainType;
use super::{Format, disk_id, disk_name, files, for_layout, volume};
use crate::backend::{Fault, Media};
use crate::codes::DRIVE_COMMAND;
use crate::disk::Disk;
use crate::fs::options::{Command, Fs, Opt, Typed};
use crate::fs::{BadBlocks, Device, Dos, Example, Found, Help, In, Medium, OwnCommand, Partition, Place};
use crate::image;
use crate::layout::Layout;
use crate::volume::{Options, Volume};

pub struct CbmDos;

pub static DOS: CbmDos = CbmDos;

const DISKS: &str = "a CBM DOS disk";

/// The help for a path that can be a pattern.
fn pattern(place: In, first: bool) -> String {
    let more = if first { "\nThe first match is used." } else { "" };
    let (example, quotes) = match place {
        In::CommandLine => ("", "\nUse quotes, for example \"8:B*\"."),
        In::Shell => (", for example 8:B*", ""),
    };
    format!(
        "On a CBM DOS disk, * in a name matches any characters and ? matches any single character{example}.\n\
         {after_star}{more}{quotes}",
        after_star = after_star_help()
    )
}

/// What a drive's DOS does with what follows a `*` in a pattern.
pub fn after_star_help() -> String {
    let kind = super::comparing_after_star();
    format!("Anything after * is ignored, except with a {kind} drive or .{} file.", image::extension_of(kind))
}

const PUT: &str = "\
A file's type on a CBM DOS disk is set by its extension on the PC:
  .prg, .seq, .usr        PRG, SEQ or USR. The extension isn't part of the name on the disk
  .p00, .s00, .u00, .r00  PRG, SEQ, USR or REL. The name on the disk is the one in the PC64 file
  .cvt                    The type and name are the ones in the Convert file
  Any other but .rel      PRG. The extension is part of the name on the disk";

const PUT_RECURSIVE: &str = "On a CBM DOS disk, -r copies a directory's contents. It doesn't create the directory or its subdirectories.";

impl Dos for CbmDos {
    fn disks(&self) -> &'static str {
        DISKS
    }

    fn help(&self, help: Help) -> Option<String> {
        let text = match help {
            Help::Pattern { place, first } => pattern(place, first),
            Help::Ls(place) => format!(
                "{}\nIn the list of a CBM DOS disk, < is a locked file and * is an unclosed file.",
                pattern(place, false)
            ),
            Help::Get(place) => format!(
                "\
{}

Files copied from a CBM DOS disk have these extensions:
  .prg, .seq, .usr  PRG, SEQ and USR files
  .p00, .s00, .u00  PRG, SEQ and USR files whose name can't be kept on a PC, as PC64 files
  .r00              REL files, as PC64 files
  .cvt              GEOS files, as Convert files",
                pattern(place, false)
            ),
            Help::Put => PUT.into(),
            Help::PutNotes => PUT_RECURSIVE.into(),
            Help::Image => "8: for a CBM DOS disk".into(),
            Help::Fs | Help::FsDefault => return None,
            Help::Example(Example::Directory) => "8:".into(),
            Help::Example(Example::NewDirectory) => "8:DATA".into(),
            Help::Example(Example::File | Example::From) => "8:BOOT".into(),
            Help::Example(Example::Text) => "8:NOTES".into(),
            Help::Example(Example::To) => "8:COPY".into(),
            Help::Example(Example::ToDrive) => "9:".into(),
        };
        Some(text)
    }

    fn options(&self, command: Command) -> Vec<Opt> {
        let flag = |id: &'static str, long: &'static str, help: &'static str| {
            Opt::new(Arg::new(id).long(long).action(ArgAction::SetTrue).help(help))
        };
        let to_ascii = || flag("to_ascii", "to-ascii", "Convert the file's contents to ASCII");
        let id = || Arg::new("id").long("id").value_name("ID").help("ID of a CBM DOS disk, 2 characters [default: random]");
        match command {
            Command::Get => vec![flag("pc64", "pc64", "Create PC64 files (.p00)"), to_ascii()],
            Command::Type => vec![to_ascii()],
            Command::Put => vec![
                Opt::new(
                    Arg::new("file_type")
                        .long("file-type")
                        .value_name("FILE_TYPE")
                        .value_parser(EnumValueParser::<PlainType>::new())
                        .help("Commodore file type [default: from the PC file's extension]"),
                ),
                Opt { first: true, ..flag("to_petscii", "to-petscii", "Convert the file's contents from ASCII to PETSCII") },
            ],
            Command::Mkdir => vec![Opt::new(
                Arg::new("blocks")
                    .long("blocks")
                    .value_name("BLOCKS")
                    .value_parser(value_parser!(u16))
                    .help("Size of the directory in blocks, required on a CBM DOS disk. A multiple of 40, minimum 120"),
            )],
            Command::Format => vec![Opt::new(id().conflicts_with("quick"))],
            Command::TestFloppy => vec![Opt::new(id())],
            Command::FormatHardDisk => Vec::new(),
        }
    }

    fn commands(&self) -> &'static [OwnCommand] {
        &[OwnCommand { name: "validate", about: "Delete unclosed files from a CBM DOS disk and recover the space" }]
    }

    fn values(&self) -> &'static [Fs] {
        &[]
    }

    fn wrong_value(&self, _: Fs, _: &dyn Dos) -> String {
        unreachable!("CBM DOS has no values of --fs")
    }

    fn has(&self, layout: &Layout) -> bool {
        for_layout(layout).is_some()
    }

    fn name(&self, disk: &Disk) -> String {
        disk.source().to_string()
    }

    fn start(&self, partitions: &[Partition]) -> String {
        format!("{}:", partitions.first().map_or("8", |p| &p.name))
    }

    fn find(&self, disk: &Arc<Disk>, media: &Media) -> io::Result<Option<Found>> {
        let Some((layout, format)) = disk.layout().and_then(|l| for_layout(&l).map(|f| (l, f))) else { return Ok(None) };
        if let Some(why) = &media.unreadable {
            return Ok(Some(Found::NoVolume(format!("{}: {}", self.name(disk), Fault::Unreadable(why.clone())))));
        }
        let open = move |dev| files::open(dev, format, layout.clone()).map(|f| Box::new(f) as _);
        // An image is the disk in drive 8, as one of an Amiga's is in DF0.
        let name = disk.floppy().unwrap_or("8").to_string();
        let whole = Partition::whole(disk, name, "CBM DOS", Arc::new(open));
        Ok(Some(Found::Volumes { table: None, partitions: vec![whole] }))
    }

    fn not_found(&self) -> &'static str {
        "not a CBM DOS disk"
    }

    fn medium(&self) -> Option<&dyn Medium> {
        Some(self)
    }

    fn check(&self, o: &Options, drive: Option<&str>) -> Result<(), String> {
        if let Some(id) = o.id {
            disk_id(id)?;
        }
        match (o.name, drive) {
            (Some(name), Some(drive)) if drive.starts_with(|c: char| c.is_ascii_digit()) => disk_name(name).map(|_| ()),
            _ => Ok(()),
        }
    }

    fn new_volume(&self, layout: Option<&Layout>, o: &Options) -> Result<Volume, String> {
        Fs::check(o.fs, self)?;
        volume::new(format(layout.expect("a CBM DOS disk has a layout")), o)
    }

    fn formats(&self, _: &Disk, _: Option<&Path>) -> bool {
        false
    }

    fn check_blocks(&self, _: &Options, _: &Typed, _: bool) -> Result<(), String> {
        Ok(())
    }

    fn format_blocks(&self, _: &Arc<Disk>, _: &Options, _: &Typed, _: bool, _: bool) -> Result<bool, String> {
        unreachable!("a CBM DOS disk has a layout")
    }
}

/// The filesystem of a disk with `l`.
fn format(l: &Layout) -> &'static Format {
    for_layout(l).expect("a CBM DOS disk's layout")
}

fn open(disk: &Arc<Disk>, l: &Layout) -> io::Result<files::Files> {
    let dev = Device::new(disk.clone(), 0, l.bytes(), disk.sector_size(), 0);
    files::open(dev, format(l), l.clone())
}

impl Medium for CbmDos {
    fn volume_name(&self, disk: &Disk, l: &Layout) -> Option<Option<String>> {
        let f = format(l);
        let name = volume::header(disk, l, f).ok().filter(|h| f.matches(h)).and_then(|h| f.name(&h));
        Some(name)
    }

    fn header(&self, l: &Layout) -> Option<u64> {
        format(l).header(l)
    }

    fn read_header(&self, disk: &Disk, l: &Layout) -> Option<io::Result<Vec<u8>>> {
        Some(volume::header(disk, l, format(l)))
    }

    fn rewritten(&self, l: &Layout) -> Option<u64> {
        format(l).header(l).filter(|_| !format(l).is_hard_disk())
    }

    fn first_track(&self, l: &Layout) -> u16 {
        format(l).first_track()
    }

    fn unwritten(&self, disk: &Arc<Disk>, l: &Layout) -> HashSet<Place> {
        if !format(l).unwritten || !disk.supports(DRIVE_COMMAND) {
            return HashSet::new();
        }
        open(disk, l).and_then(|files| files.free_sectors()).ok().flatten().unwrap_or_default()
    }

    fn bad_blocks(&self, disk: &Arc<Disk>, l: &Layout) -> io::Result<Option<Box<dyn BadBlocks>>> {
        match format(l).is_hard_disk() {
            true => Ok(Some(Box::new(open(disk, l)?))),
            false => Ok(None),
        }
    }

    fn for_copy(&self, l: &Layout, header: &[u8]) -> Option<Volume> {
        Some(volume::for_copy(format(l), format(l).id(header).unwrap_or(*b"00")))
    }
}

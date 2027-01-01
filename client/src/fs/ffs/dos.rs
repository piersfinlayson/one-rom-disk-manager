//! AmigaDOS's row in the table of DOSes.

use std::io;
use std::path::Path;
use std::sync::Arc;

use clap::{Arg, ArgAction};

use super::rdb::Rdb;
use super::{hard_disk, types, volume};
use crate::backend::Media;
use crate::disk::Disk;
use crate::files::floppy_name;
use crate::drive;
use crate::fs::options::{Command, Fs, Opt, Typed, check_id};
use crate::fs::{Dos, Example, Found, Help, Medium, OwnCommand, Partition};
use crate::layout::{Layout, amiga};
use crate::system::Disks;
use crate::volume::{Options, Volume};

pub struct AmigaDos;

pub static DOS: AmigaDos = AmigaDos;

const DISKS: &str = "an Amiga disk";

pub const FFS_INTL: Fs = Fs("ffs-intl");
pub const OFS: Fs = Fs("ofs");

/// Whether the system or the image file's extension says that a disk without tracks is an
/// Amiga's, and so one `format` can partition.
pub fn partitions(disk: &Disk, image: Option<&Path>) -> bool {
    let extension = image.and_then(|f| f.extension()).and_then(|e| e.to_str());
    disk.machine().is_some_and(|m| m.disks() == Some(Disks::Amiga)) || extension.is_some_and(|e| e.eq_ignore_ascii_case("hdf") || e.eq_ignore_ascii_case("adf"))
}

#[cfg(not(windows))]
const MOUNT: &str = "Mount an Amiga hard disk as DIR/disk.hdf or a floppy disk as DIR/disk.adf";
#[cfg(windows)]
const MOUNT: &str = "Mount an Amiga hard disk as DIR\\disk.hdf or a floppy disk as DIR\\disk.adf";

impl Dos for AmigaDos {
    fn disks(&self) -> &'static str {
        DISKS
    }

    fn help(&self, help: Help) -> Option<String> {
        let text = match help {
            Help::Pattern { .. } | Help::Ls(_) | Help::Get(_) | Help::Put | Help::PutNotes => return None,
            Help::Image => "DF0: for an Amiga disk",
            Help::Fs => "ofs requires a floppy disk",
            Help::FsDefault => "ffs-intl",
            Help::Example(Example::Directory | Example::NewDirectory | Example::To | Example::ToDrive) => "DH0:Test",
            Help::Example(Example::File) => "DH0:Test/large.bin",
            Help::Example(Example::Text) => "DH0:S/Startup-Sequence",
            Help::Example(Example::From) => "Workbench:S/Startup-Sequence",
        };
        Some(text.into())
    }

    fn options(&self, command: Command) -> Vec<Opt> {
        match command {
            Command::FormatHardDisk => vec![Opt::new(
                Arg::new("entire_disk")
                    .long("entire-disk")
                    .action(ArgAction::SetTrue)
                    .help("Partition the entire disk. An A600 can use only the first 4 GiB"),
            )],
            _ => Vec::new(),
        }
    }

    fn commands(&self) -> &'static [OwnCommand] {
        &[OwnCommand { name: "mount", about: MOUNT }]
    }

    fn values(&self) -> &'static [Fs] {
        &[FFS_INTL, OFS]
    }

    // KEPT: the error differs for a disk without --fs of its own.
    fn wrong_value(&self, _: Fs, disk: &dyn Dos) -> String {
        match disk.values() {
            [] => format!("--fs requires {DISKS}"),
            _ => format!("--fs ffs-intl and ofs require {DISKS}"),
        }
    }

    fn has(&self, layout: &Layout) -> bool {
        matches!(layout.kind, amiga::DD | amiga::HD)
    }

    fn name(&self, disk: &Disk) -> String {
        disk.floppy().unwrap_or("DF0").to_string()
    }

    fn start(&self, _: &[Partition]) -> String {
        "DH0:".into()
    }

    fn find(&self, disk: &Arc<Disk>, _: &Media) -> io::Result<Option<Found>> {
        let open = |dos_type| Arc::new(move |dev| types::open(dev, dos_type));
        if let Some(rdb) = Rdb::read(disk)? {
            let table = format!(
                "Geometry: {} cylinders, {} head{}, {} sectors per track",
                rdb.cylinders,
                rdb.heads,
                if rdb.heads == 1 { "" } else { "s" },
                rdb.sectors
            );
            let partitions = rdb.partitions.into_iter().map(|p| Partition {
                bootable: p.bootable,
                first_byte: p.first_byte(),
                bytes: p.bytes(),
                block_size: p.block_size(),
                reserved: p.reserved,
                filesystem: types::describe(p.dos_type),
                open: open(p.dos_type),
                name: p.name,
            });
            return Ok(Some(Found::Volumes { table: Some(table), partitions: partitions.collect() }));
        }
        let boot = disk.read(0, 4)?;
        if boot.len() < 4 || &boot[..3] != b"DOS" {
            return Ok(None);
        }
        let dos_type = u32::from_be_bytes(boot[..4].try_into().expect("4 bytes"));
        let whole = Partition::whole(disk, floppy_name(disk), &types::describe(dos_type), open(dos_type));
        Ok(Some(Found::Volumes { table: None, partitions: vec![Partition { reserved: 2, ..whole }] }))
    }

    fn not_found(&self) -> &'static str {
        "unknown filesystem type"
    }

    fn medium(&self) -> Option<&dyn Medium> {
        None
    }

    // KEPT: a name typed for an Apple II's drive is checked by the same rules.
    fn check(&self, o: &Options, drive: Option<&str>) -> Result<(), String> {
        match (o.name, drive) {
            (Some(name), Some(drive)) if !drive.starts_with(|c: char| c.is_ascii_digit()) => {
                hard_disk::volume_label(name).map(|_| ())
            }
            _ => Ok(()),
        }
    }

    fn new_volume(&self, _: Option<&Layout>, o: &Options) -> Result<Volume, String> {
        Fs::check(o.fs, self)?;
        check_id(o.id, self)?;
        volume::new(o.name.unwrap_or("Empty"), o.fs.unwrap_or(FFS_INTL))
    }

    fn formats(&self, _: &Disk, _: Option<&Path>) -> bool {
        false
    }

    fn check_blocks(&self, _: &Options, _: &Typed, _: bool) -> Result<(), String> {
        Ok(())
    }

    fn format_blocks(&self, disk: &Arc<Disk>, o: &Options, own: &Typed, quick: bool, yes: bool) -> Result<bool, String> {
        if o.fs == Some(OFS) {
            return Err("--fs ofs is for a floppy disk".into());
        }
        check_id(o.id, self)?;
        if o.single_sided {
            return Err(drive::single_sided_required());
        }
        if quick {
            return Err("--quick requires a floppy disk".into());
        }
        hard_disk::run(disk, o.name.unwrap_or("Work"), own.has("entire_disk"), yes)
    }
}

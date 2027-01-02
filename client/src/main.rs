mod backend;
mod blocks;
mod cbm_dos;
// The simulator in the tests uses the values the client doesn't.
#[cfg_attr(not(all(test, unix)), allow(dead_code))]
mod codes;
mod disk;
mod drive;
mod files;
mod floppy;
mod frame;
mod fs;
mod hard_disk;
mod image;
mod layout;
#[cfg(test)]
mod lists;
mod longs;
mod modules;
mod mount;
mod pipe;
mod reboot;
mod shell;
mod stop;
#[cfg(test)]
mod stops;
mod system;
mod text;
mod volume;

#[cfg(all(test, unix))]
#[path = "../examples/amiga-sim/sim.rs"]
mod sim;

#[cfg(target_os = "linux")]
mod fuse;
#[cfg(target_os = "macos")]
mod nfs;
#[cfg(windows)]
mod winfsp;

use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;

use clap::{Args as ClapArgs, CommandFactory, FromArgMatches, Parser, Subcommand};

use crate::backend::{Backend, FileBackend};
use crate::disk::Disk;
use crate::files::{CpArgs, FileArgs, FileCommand, GetArgs, InfoArgs, LsArgs, MkdirArgs, MvArgs, PutArgs, RmArgs, Session};
use crate::fs::options::{self, Fs, Own, Typed};
use crate::fs::{Example, Help, In};
use crate::pipe::{PipeBackend, Reason};
use crate::system::Disks;
use crate::volume::Options;

/// The names of the file a mounted disk appears as.
const HARD_DISK_FILE: &str = "disk.hdf";
const FLOPPY_DISK_FILE: &str = "disk.adf";

#[derive(Parser)]
#[command(
    name = "or-dm",
    version,
    about = "Manage a retro computer's disks from a PC, over USB, via One ROM.",
    after_help = general_help(),
    arg_required_else_help = true
)]
struct Args {
    #[command(subcommand)]
    command: Command,
}

/// A drive's name. The Disk Manager ROM lists the drives there are.
fn drive_name(name: &str) -> Result<String, std::convert::Infallible> {
    Ok(name.to_ascii_lowercase())
}

/// The disk a command works on.
#[derive(ClapArgs)]
struct DiskArgs {
    #[command(flatten)]
    source: Source,

    /// Drive, required with --serial
    #[arg(long, value_parser = drive_name, conflicts_with = "image", required_unless_present = "image")]
    drive: Option<String>,
}

#[derive(ClapArgs)]
#[group(required = true, multiple = false)]
struct Source {
    /// Disk image file
    #[arg(long, value_name = "FILE")]
    image: Option<PathBuf>,

    /// One ROM serial port
    #[arg(long, value_name = "PORT")]
    serial: Option<String>,
}

/// A file command's arguments with the disk it works on.
#[derive(ClapArgs)]
struct On<T: ClapArgs> {
    #[command(flatten)]
    disk: DiskArgs,

    #[command(flatten)]
    args: T,
}

macro_rules! mount_help {
    ($more:literal) => {
        concat!(
            "Changes to the file are applied to the Amiga's disk. Press Ctrl-C to unmount DIR and exit.\n",
            "DIR is also unmounted if the Amiga resets or the floppy disk is changed.\n",
            $more
        )
    };
}

// The NFS client in macOS waits for a server that has gone.
#[cfg(target_os = "macos")]
const MOUNT_HELP: &str =
    mount_help!("Ending or-dm any other way can hang a program that is writing to the file, and can panic macOS.");
#[cfg(target_os = "linux")]
const MOUNT_HELP: &str = mount_help!("Requires FUSE.");
#[cfg(windows)]
const MOUNT_HELP: &str = mount_help!("Requires WinFsp.");

fn general_help() -> String {
    let port = if cfg!(windows) {
        "a COM port"
    } else if cfg!(target_os = "macos") {
        "a /dev/cu.usbmodem* device"
    } else {
        "a /dev/ttyACM* device"
    };
    format!(
        "One ROM's serial port is {port}.\n\
         {}\n\
         A path on a floppy disk image starts with {}.",
        system::notes().collect::<Vec<_>>().join("\n"),
        fs::list(&fs::help(Help::Image))
    )
}

#[derive(Subcommand)]
enum Command {
    /// Format a floppy disk, hard disk or disk image
    #[command(after_help = image::created_help())]
    Format {
        #[command(flatten)]
        disk: DiskArgs,

        /// Volume name [default: Empty, or Work on an Amiga hard disk]
        #[arg(long)]
        name: Option<String>,

        #[arg(long, help = fs::options::fs_help(), value_parser = Fs::parser())]
        fs: Option<Fs>,

        #[command(flatten)]
        own: Own<options::Format>,

        #[arg(long, conflicts_with = "quick", help = drive::single_sided_help("Format"))]
        single_sided: bool,

        /// Erase only the directory. The floppy disk must already be formatted
        #[arg(long)]
        quick: bool,

        #[command(flatten)]
        hard_disk: Own<options::FormatHardDisk>,

        /// Answer yes to every question
        #[arg(long)]
        yes: bool,
    },
    /// Display a disk's partitions and volumes
    Info(On<InfoArgs>),
    /// List a directory
    #[command(after_help = files::ls_help(In::CommandLine))]
    Ls(On<LsArgs>),
    /// Copy from a disk to the PC
    #[command(after_help = files::get_help(In::CommandLine))]
    Get(On<GetArgs>),
    /// Copy from the PC to a disk
    #[command(after_help = files::put_help())]
    Put(On<PutArgs>),
    /// Copy from a disk drive to a disk drive
    #[command(after_help = files::pattern_help(In::CommandLine))]
    Cp {
        /// One ROM serial port
        #[arg(long, value_name = "PORT")]
        serial: String,

        /// Drive to copy from
        #[arg(long, value_name = "DRIVE", value_parser = drive_name)]
        from_drive: String,

        /// Drive to copy to
        #[arg(long, value_name = "DRIVE", value_parser = drive_name)]
        to_drive: String,

        #[command(flatten)]
        args: CpArgs,
    },
    /// Create a directory
    Mkdir(On<MkdirArgs>),
    /// Delete a file or empty directory
    #[command(after_help = files::pattern_help(In::CommandLine))]
    Rm(On<RmArgs>),
    /// Move or rename a file or directory
    Mv(On<MvArgs>),
    /// Write a file to standard output
    #[command(after_help = files::first_help(In::CommandLine))]
    Type(On<FileArgs>),
    #[command(about = fs::about("validate"))]
    Validate {
        #[command(flatten)]
        source: Source,

        // It doesn't support an Amiga's disks.
        /// Drive, required with --serial
    #[arg(long, value_parser = drive_name, conflicts_with = "image", required_unless_present = "image")]
        drive: Option<String>,
    },
    /// Read a floppy disk and store it as a disk image file
    ReadDisk {
        #[command(flatten)]
        floppy: FloppyArgs,

        /// Answer yes to every question
        #[arg(long)]
        yes: bool,

        /// Output disk image file
        file: PathBuf,
    },
    /// Write a disk image file to a floppy disk
    WriteDisk {
        #[command(flatten)]
        floppy: FloppyArgs,

        /// Answer yes to every question
        #[arg(long)]
        yes: bool,

        /// Verify the disk after writing
        #[arg(long)]
        verify: bool,

        /// Input disk image file
        file: PathBuf,
    },
    /// Copy a complete floppy disk to another floppy disk
    #[command(after_help = "If the copy is to the same drive you will be asked to swap disks.")]
    CopyFloppy {
        /// One ROM serial port
        #[arg(long, value_name = "PORT")]
        serial: String,

        /// Floppy drive to copy from
        #[arg(long, value_name = "DRIVE", value_parser = drive_name)]
        from_drive: String,

        /// Floppy drive to copy to
        #[arg(long, value_name = "DRIVE", value_parser = drive_name)]
        to_drive: String,

        /// Answer yes to every question
        #[arg(long)]
        yes: bool,
    },
    /// Erase and test a floppy disk
    TestFloppy {
        #[command(flatten)]
        floppy: FloppyArgs,

        /// Answer yes to every question
        #[arg(long)]
        yes: bool,

        /// Number of passes
        #[arg(long, default_value_t = 2, value_parser = clap::value_parser!(u32).range(1..))]
        passes: u32,

        /// Volume name [default: Empty]
        #[arg(long)]
        name: Option<String>,

        #[command(flatten)]
        own: Own<options::TestFloppy>,

        #[arg(long, help = drive::single_sided_help("Test and format"))]
        single_sided: bool,

        #[arg(long, help = fs::options::fs_help(), value_parser = Fs::parser())]
        fs: Option<Fs>,
    },
    #[command(about = fs::about("mount"), after_help = MOUNT_HELP)]
    Mount {
        /// One ROM serial port
        #[arg(long, value_name = "PORT")]
        serial: String,

        /// Drive
        #[arg(long, value_parser = drive_name)]
        drive: String,

        #[cfg_attr(not(windows), doc = "Mount point which disk.hdf or disk.adf is created in")]
        #[cfg_attr(windows, doc = "Free drive letter, for example X:, or a directory that doesn't exist")]
        #[arg(long, value_name = "DIR")]
        dir: PathBuf,

        /// TCP port of the NFS server this command starts on macOS at 127.0.0.1
        #[cfg(target_os = "macos")]
        #[arg(long = "port", value_name = "TCP_PORT", default_value_t = 11111, value_parser = clap::value_parser!(u16).range(1..))]
        port: u16,
    },
    /// Run file commands interactively
    Shell {
        #[command(flatten)]
        disk: DiskArgs,

        /// Answer yes to every question
        #[arg(long)]
        yes: bool,
    },
    /// Replace the Disk Manager ROM with another ROM image and reboot the system
    #[command(after_help = "The Disk Manager ROM must be running.")]
    Reboot {
        /// One ROM serial port
        #[arg(long, value_name = "PORT")]
        serial: String,

        /// ROM image file
        #[arg(long, value_name = "FILE")]
        image: PathBuf,

        /// Transform an Amiga ROM image
        #[arg(long, value_name = "TRANSFORM")]
        transform: Option<Transform>,
    },
}

/// `reboot`'s transforms of the ROM image.
#[derive(Clone, Copy, clap::ValueEnum)]
enum Transform {
    #[value(name = "swap_bytes")]
    SwapBytes,
}

/// The floppy drive a floppy command works on.
#[derive(ClapArgs)]
struct FloppyArgs {
    /// One ROM serial port
    #[arg(long, value_name = "PORT")]
    serial: String,

    /// Drive
    #[arg(long, value_parser = drive_name)]
    drive: String,
}

fn floppy_disk(f: &FloppyArgs) -> Result<Arc<Disk>, String> {
    image_disk(f, false)
}

/// The disk of a command that reads or writes a disk's image. With `blocks` it can be in a
/// drive that a card controls.
fn image_disk(f: &FloppyArgs, blocks: bool) -> Result<Arc<Disk>, String> {
    stop::install()?;
    let b = PipeBackend::open(&f.serial, &f.drive, &[]).map_err(|e| e.to_string())?;
    if b.floppy().is_none() && !(blocks && b.drive().is_some_and(|d| d.is_block())) {
        return Err(format!("{}: not a floppy drive", b.name()));
    }
    Ok(Arc::new(Disk::new(Box::new(b))))
}

/// The disks of a copy between drives. The second is None when both are one
/// drive.
fn open_pair(serial: &str, from: &str, to: &str, files: Option<[&str; 2]>) -> Result<(Arc<Disk>, Option<Arc<Disk>>), String> {
    stop::install()?;
    let (from, to) = PipeBackend::open_pair(serial, from, to, files).map_err(|e| e.to_string())?;
    let disk = |b: PipeBackend| Arc::new(Disk::new(Box::new(b)));
    Ok((disk(from), to.map(disk)))
}

fn copy_floppy(serial: &str, from: String, to: String, yes: bool) -> Result<bool, String> {
    let (from, to) = open_pair(serial, &from, &to, None)?;
    // A hard disk has no floppy drive and no layout.
    for disk in [Some(&from), to.as_ref()].into_iter().flatten() {
        if disk.floppy().is_none() && disk.layout().is_none() {
            return Err(format!("{}: not a floppy drive", disk.source()));
        }
    }
    let name = floppy::in_sentence(&from, &files::floppy_name(&from));
    floppy::copy(&from, to.as_ref(), yes, || {
        files::wait_for_enter(&format!("Insert the destination disk in {name} and press Enter."))
    })
}

fn cp(serial: &str, from: String, to: String, args: CpArgs) -> Result<(), String> {
    let (from, to) = open_pair(serial, &from, &to, Some(args.paths()))?;
    let mut source = Session::open(from)?;
    match to {
        Some(to) => Session::open(to)?.copy_from(&mut source, &args),
        None => source.run(&FileCommand::Cp(args)),
    }
}

/// Prints the error, if there is one, and closes the session with BYE. False
/// is a command that finished and found a fault, for example a bad track.
fn finish(r: Result<bool, String>) -> ExitCode {
    match r {
        Ok(ok) => {
            pipe::bye(Reason::Finished, "");
            if ok { ExitCode::SUCCESS } else { ExitCode::FAILURE }
        }
        Err(e) => {
            if !e.is_empty() {
                eprintln!("{e}");
            }
            if stop::requested() || e == text::CANCELLED {
                pipe::bye(Reason::Aborted, "");
            } else {
                pipe::bye(Reason::Error, &e);
            }
            ExitCode::FAILURE
        }
    }
}

fn open(source: &Source, drive: Option<&str>, files: &[&str]) -> Result<Box<dyn Backend>, String> {
    match (&source.image, &source.serial) {
        (Some(image), _) => Ok(Box::new(FileBackend::open(image)?)),
        (None, Some(serial)) => {
            let drive = drive.expect("clap requires one with --serial");
            Ok(Box::new(PipeBackend::open(serial, drive, files).map_err(|e| e.to_string())?))
        }
        (None, None) => unreachable!("clap requires one of them"),
    }
}

fn open_disk(d: &DiskArgs, files: &[&str]) -> Result<Box<dyn Backend>, String> {
    open(&d.source, d.drive.as_deref(), files)
}

/// Runs a file command or the shell.
fn files(disk: &DiskArgs, command: Option<FileCommand>, yes: bool) -> Result<(), String> {
    stop::install()?;
    let backend = open_disk(disk, &command.as_ref().map_or(vec![], FileCommand::paths))?;
    if let (Some(image), Some(FileCommand::Info(_))) = (&disk.source.image, &command) {
        println!("{}: {} sectors", image.display(), backend.sector_count());
    }
    let disk = Arc::new(Disk::new(backend));
    let mut session = if command.is_some() { Session::open(disk)? } else { Session::open_shell(disk)? };
    if yes {
        session.answer_yes();
    }
    match command {
        Some(c) => session.run(&c),
        None => shell::run(&mut session),
    }
}

struct FormatOptions<'a> {
    volume: Options<'a>,
    quick: bool,
    /// The options for a hard disk.
    own: &'a Typed,
    yes: bool,
}

/// Checks `--name` and `--id` before connecting, when the drive's name
/// identifies the disk's filesystem.
fn check_options(o: &Options, drive: Option<&str>) -> Result<(), String> {
    fs::all().rev().try_for_each(|d| d.check(o, drive))
}

/// Formats a hard disk, floppy disk or image file. Creates an image file that
/// doesn't exist, when its extension is for disks of one size.
fn format(disk: &DiskArgs, o: &FormatOptions) -> Result<bool, String> {
    stop::install()?;
    check_options(&o.volume, disk.drive.as_deref())?;
    let image = disk.source.image.as_deref();
    if let Some(file) = image
        && !file.exists()
        && !o.quick
        && o.own.first().is_none()
        && let Some(l) = image::for_file(file).and_then(|f| f.only_layout())
    {
        return floppy::create_image(file, &l, o.volume, o.yes);
    }
    let b = open_disk(disk, &[])?;
    if let Some(image) = image {
        println!("{}: {} sectors", image.display(), b.sector_count());
    }
    let floppy = b.floppy().is_some() || b.layout().is_some();
    let disk = Arc::new(Disk::new(b));
    if floppy {
        if let Some(option) = o.own.first() {
            return Err(format!("--{} is for a hard disk", option.replace('_', "-")));
        }
        return floppy::format(&disk, image, o.volume, o.quick, o.yes);
    }
    let dos = match fs::all().find(|d| d.formats(&disk, image)) {
        Some(own) => own,
        None => {
            // Only an Amiga's hard disk can be partitioned.
            if disk.machine().is_some_and(|m| m.disks() != Some(Disks::Amiga)) {
                return Err(format!("{}: or-dm {} is too old for this drive. Update or-dm.", disk.source(), env!("CARGO_PKG_VERSION")));
            }
            let dos = match (fs::ffs::partitions(&disk, image), o.volume.fs) {
                (true, _) => fs::ffs::FFS_INTL.dos(),
                (false, Some(value)) => value.dos(),
                (false, None) => return Err(format!("{}: format requires --fs", disk.source())),
            };
            // A filesystem of another DOS has the errors of its own disks, and then
            // nothing is written.
            if let Some(value) = o.volume.fs
                && let other = value.dos()
                && !std::ptr::addr_eq(other, dos)
            {
                other.check_blocks(&o.volume, o.own, o.quick)?;
                return Err(format!("--fs {} requires {}", value.0, other.disks()));
            }
            dos
        }
    };
    dos.format_blocks(&disk, &o.volume, o.own, o.quick, o.yes)
}

fn mount(serial: &str, drive: &str, dir: &Path, #[cfg(target_os = "macos")] port: u16) -> Result<(), String> {
    stop::install()?;
    #[cfg(windows)]
    let mount_point = winfsp::mount_point(dir)?;
    #[cfg(not(windows))]
    match std::fs::metadata(dir) {
        Ok(m) if m.is_dir() => {}
        Ok(_) => return Err(format!("{}: not a directory", dir.display())),
        Err(e) => return Err(format!("{}: {}", dir.display(), text::os(&e))),
    }
    let backend = PipeBackend::open(serial, drive, &[]).map_err(|e| e.to_string())?;
    let disk = Arc::new(Disk::new(Box::new(backend)));
    if disk.floppy().is_some() && disk.size() == 0 {
        return Err(format!("{}: no disk", files::floppy_name(&disk)));
    }
    if let Some(l) = disk.layout() {
        fs::check_command("mount", fs::of(&l)).map_err(|e| format!("{}: {e}", files::floppy_name(&disk)))?;
    }
    disk.end_on_change();
    let (file, read_only) = match disk.floppy() {
        Some(_) => (FLOPPY_DISK_FILE, disk.media().is_ok_and(|m| m.write_protected)),
        None => (HARD_DISK_FILE, false),
    };
    let report = Arc::new(mount::Report::new(disk.clone(), dir, file));

    #[cfg(target_os = "macos")]
    nfs::mount(disk.clone(), read_only, port, report)?;
    #[cfg(target_os = "linux")]
    fuse::mount(disk.clone(), read_only, report)?;
    #[cfg(windows)]
    winfsp::mount(disk.clone(), read_only, report, &mount_point)?;

    if disk.has_ended() {
        // The mount has displayed why. The session is still open when the
        // disk was changed.
        pipe::bye(Reason::Error, &disk.wait_ended());
        return Err(String::new());
    }
    Ok(())
}

/// The commands, as they are parsed and as help displays them.
fn command() -> clap::Command {
    // The shell's put defaults the path to the current directory. The
    // single command has no current directory, so the path is required. A
    // path defaults differently in the shell and on the command line.
    let command = Args::command()
        .mut_subcommand("put", |c| {
            c.mut_arg("path", |a| a.required(true).help(fs::example("File or directory on the disk, for example {}", Example::Directory, &[])))
        })
        .mut_subcommand("cp", |c| c.mut_arg("to", |a| a.help(fs::example("Destination path, for example {}", Example::ToDrive, &[]))))
        .mut_subcommand("ls", |c| {
            let help = "Path on the disk, for example {} [default: the first volume's root]";
            c.mut_arg("path", |a| a.help(fs::example(help, Example::Directory, &[])))
        });
    with_drives(command)
}

/// Ends the help of every command that has a drive with the drives it can use.
fn with_drives(mut command: clap::Command) -> clap::Command {
    use system::Command::{Any, Floppy, Mount, Validate};
    let commands = [
        ("format", Any),
        ("info", Any),
        ("ls", Any),
        ("get", Any),
        ("put", Any),
        ("cp", Any),
        ("mkdir", Any),
        ("rm", Any),
        ("mv", Any),
        ("type", Any),
        ("shell", Any),
        ("validate", Validate),
        ("read-disk", Floppy),
        ("write-disk", Floppy),
        ("copy-floppy", Floppy),
        ("test-floppy", Floppy),
        ("mount", Mount),
    ];
    for (name, uses) in commands {
        command = command.mut_subcommand(name, |c| {
            let mut help: Vec<String> = c.get_after_help().map(|h| h.to_string()).into_iter().collect();
            help.push(system::drives_help(uses));
            if matches!(name, "read-disk" | "write-disk") {
                help.push(image::extensions_help());
            }
            c.after_help(help.join("\n\n"))
        });
    }
    command
}

fn main() -> ExitCode {
    let command = command();
    let args = command
        .try_get_matches()
        .and_then(|m| {
            modules::set_command(m.subcommand_name().unwrap_or("or-dm"));
            Args::from_arg_matches(&m)
        })
        .unwrap_or_else(|e| e.exit());
    let run = match args.command {
        Command::Format {
            disk,
            name,
            fs,
            own,
            single_sided,
            quick,
            hard_disk,
            yes,
        } => {
            let options = FormatOptions {
                volume: Options {
                    name: name.as_deref(),
                    fs,
                    id: own.value::<String>("id").map(String::as_str),
                    single_sided,
                },
                quick,
                own: &hard_disk,
                yes,
            };
            return finish(format(&disk, &options));
        }
        Command::ReadDisk { floppy, yes, file } => {
            return finish(image_disk(&floppy, true).and_then(|d| floppy::read_disk(&d, &file, yes)));
        }
        Command::WriteDisk { floppy, yes, verify, file } => {
            return finish(image_disk(&floppy, true).and_then(|d| floppy::write_disk(&d, &file, yes, verify)));
        }
        Command::CopyFloppy {
            serial,
            from_drive,
            to_drive,
            yes,
        } => return finish(copy_floppy(&serial, from_drive, to_drive, yes)),
        Command::Cp {
            serial,
            from_drive,
            to_drive,
            args,
        } => return finish(cp(&serial, from_drive, to_drive, args).map(|()| true)),
        Command::TestFloppy {
            floppy,
            yes,
            passes,
            name,
            own,
            single_sided,
            fs,
        } => {
            let options = Options {
                name: name.as_deref(),
                fs,
                id: own.value::<String>("id").map(String::as_str),
                single_sided,
            };
            if let Err(e) = check_options(&options, Some(&floppy.drive)) {
                return finish(Err(e));
            }
            return finish(floppy_disk(&floppy).and_then(|d| floppy::test_floppy(&d, passes, options, yes)));
        }
        Command::Mount {
            serial,
            drive,
            dir,
            #[cfg(target_os = "macos")]
            port,
        } => {
            let r = mount(
                &serial,
                &drive,
                &dir,
                #[cfg(target_os = "macos")]
                port,
            );
            return finish(r.map(|()| true));
        }
        Command::Reboot { serial, image, transform } => {
            let swap_bytes = matches!(transform, Some(Transform::SwapBytes));
            let r = stop::install().and_then(|()| reboot::run(&serial, &image, swap_bytes));
            return finish(r.map(|()| true));
        }
        Command::Shell { disk, yes } => (disk, None, yes),
        Command::Info(on) => (on.disk, Some(FileCommand::Info(on.args)), false),
        Command::Ls(on) => (on.disk, Some(FileCommand::Ls(on.args)), false),
        Command::Get(on) => (on.disk, Some(FileCommand::Get(on.args)), false),
        Command::Put(on) => (on.disk, Some(FileCommand::Put(on.args)), false),
        Command::Mkdir(on) => (on.disk, Some(FileCommand::Mkdir(on.args)), false),
        Command::Rm(on) => (on.disk, Some(FileCommand::Rm(on.args)), false),
        Command::Mv(on) => (on.disk, Some(FileCommand::Mv(on.args)), false),
        Command::Type(on) => (on.disk, Some(FileCommand::Type(on.args)), false),
        Command::Validate { source, drive } => (DiskArgs { source, drive }, Some(FileCommand::Validate), false),
    };
    let (disk, command, yes) = run;
    finish(files(&disk, command, yes).map(|()| true))
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// `--drive` accepts any name, because the Disk Manager ROM lists the drives.
    #[test]
    fn any_drive_name_is_accepted() {
        for drive in ["8", "30:1", "DF0", "fd0", "8:2"] {
            let args = Args::try_parse_from(["or-dm", "validate", "--serial", "x", "--drive", drive]).unwrap();
            let Command::Validate { drive: got, .. } = args.command else { unreachable!() };
            assert_eq!(got.unwrap(), drive.to_ascii_lowercase());
        }
    }

    /// Runs `format` as typed, for tests in other modules.
    pub(crate) fn run_format(words: &[&str]) -> Result<bool, String> {
        let args = Args::try_parse_from(words).map_err(|e| e.to_string())?;
        let Command::Format { disk, name, fs, own, single_sided, quick, hard_disk, yes } = args.command else { unreachable!("format") };
        let id = own.value::<String>("id").map(String::as_str);
        let volume = Options { name: name.as_deref(), fs, id, single_sided };
        format(&disk, &FormatOptions { volume, quick, own: &hard_disk, yes })
    }

    /// With any name accepted, the drive is checked when it's connected to.
    #[cfg(unix)]
    #[test]
    fn a_hard_disk_is_not_a_floppy_drive() {
        use serialport::SerialPort;
        let path = crate::fs::ffs::tests::image("k8.hdf", 16, 3);
        let (sim_end, client_end) = sim::pair();
        let port = client_end.name().unwrap();
        drop(client_end);
        let file = std::fs::File::options().read(true).write(true).open(&path).unwrap();
        let config = sim::Config { drives: [Some(file), None], ..Default::default() };
        std::thread::spawn(move || sim::Amiga::new(sim_end, config).run());
        let error = copy_floppy(&port, "hd0".into(), "hd0".into(), true);
        assert_eq!(error, Err("HD0: not a floppy drive".to_string()));
    }

    /// `format` of a disk or image it can't format fails and changes nothing.
    fn format_fails(disk: &DiskArgs, fs: Option<Fs>, image: &Path, error: &str) {
        let before = std::fs::read(image).unwrap();
        let volume = Options { name: None, fs, id: None, single_sided: false };
        let own = Typed::none(options::Command::FormatHardDisk);
        let options = FormatOptions { volume, quick: false, own: &own, yes: true };
        assert_eq!(format(disk, &options), Err(error.to_string()));
        assert!(before == std::fs::read(image).unwrap(), "{} changed", image.display());
    }

    /// Y128.
    #[cfg(unix)]
    #[test]
    fn format_of_a_hard_disk_on_another_system_writes_nothing() {
        use serialport::SerialPort;
        let path = crate::fs::ffs::tests::image("y128.hdf", 16, 3);
        let (sim_end, client_end) = sim::pair();
        let port = client_end.name().unwrap();
        drop(client_end);
        let file = std::fs::File::options().read(true).write(true).open(&path).unwrap();
        let config = sim::Config { drives: [Some(file), None], machine: "Atari", ..Default::default() };
        std::thread::spawn(move || sim::Amiga::new(sim_end, config).run());
        let disk = DiskArgs { source: Source { image: None, serial: Some(port) }, drive: Some("hd0".into()) };
        let error = format!("HD0: or-dm {} is too old for this drive. Update or-dm.", env!("CARGO_PKG_VERSION"));
        format_fails(&disk, None, &path, &error);
    }

    /// Y129.
    #[test]
    fn format_prodos_of_an_amiga_hard_disk_writes_nothing() {
        let path = crate::fs::ffs::tests::image("y129.hdf", 16, 3);
        let disk = DiskArgs { source: Source { image: Some(path.clone()), serial: None }, drive: None };
        format_fails(&disk, Some(Fs("prodos")), &path, "--fs prodos requires an Apple II disk");
    }

    /// D8: nothing says that the file is an Amiga's.
    #[test]
    fn format_of_an_unknown_image_writes_nothing() {
        let path = crate::fs::ffs::tests::image("d8.img", 16, 3);
        let disk = DiskArgs { source: Source { image: Some(path.clone()), serial: None }, drive: None };
        format_fails(&disk, None, &path, &format!("{}: format requires --fs", path.display()));
    }

    /// D8.
    #[test]
    fn fs_partitions_an_unknown_image() {
        let path = crate::fs::ffs::tests::image("d8-fs.img", 16, 3);
        std::fs::write(&path, vec![0; 8 << 20]).unwrap();
        let disk = DiskArgs { source: Source { image: Some(path.clone()), serial: None }, drive: None };
        let volume = Options { name: None, fs: Some(Fs("ffs-intl")), id: None, single_sided: false };
        let own = Typed::none(options::Command::FormatHardDisk);
        assert_eq!(format(&disk, &FormatOptions { volume, quick: false, own: &own, yes: true }), Ok(true));
        assert_eq!(&std::fs::read(&path).unwrap()[..4], b"RDSK");
    }

    /// Y130: an image of up to 2,048 bytes ends in an error, whatever its extension.
    #[test]
    fn small_images_end_in_an_error() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp/y130");
        std::fs::create_dir_all(&dir).unwrap();
        let extensions = ["adf", "d64", "d67", "d71", "d80", "d81", "d82", "d90", "d13", "do", "dsk", "po", "hdv", "2mg", "hdf"];
        for extension in extensions {
            let path = dir.join(format!("small.{extension}"));
            for size in 0..=2048 {
                std::fs::write(&path, vec![0; size]).unwrap();
                let disk = DiskArgs { source: Source { image: Some(path.clone()), serial: None }, drive: None };
                let Command::Ls(on) = Args::try_parse_from(["or-dm", "ls", "--image", "x"]).unwrap().command else { unreachable!() };
                let ls = |b| Session::open(Arc::new(Disk::new(b)))?.run(&FileCommand::Ls(on.args));
                assert!(open_disk(&disk, &[]).and_then(ls).is_err(), "{extension} {size}");
            }
        }
    }

    /// Y131.
    #[test]
    fn put_converts_to_one_form() {
        let parse = |options: &[&str]| {
            let words = ["or-dm", "put", "--image", "x.d64"].iter().chain(options).chain(&["a", "8:"]);
            Args::try_parse_from(words)
        };
        assert!(parse(&["--to-apple"]).is_ok());
        assert!(parse(&["--to-petscii"]).is_ok());
        assert!(parse(&["--to-apple", "--to-petscii"]).is_err());
    }
}

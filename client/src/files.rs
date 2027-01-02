//! File commands on the disk's partitions, run once from the command line or
//! from the shell.

use std::collections::HashSet;
use std::fs::File;
use std::io::{self, BufWriter, IsTerminal, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use chrono::{Local, NaiveDate};
use clap::{Args, Subcommand};
use rustyline::DefaultEditor;
use rustyline::error::ReadlineError;

use crate::disk::Disk;
use crate::drive;
use crate::{image, pipe, stop, text};
use crate::fs::options::{self, Command, Own, Typed};
use crate::fs::pc::{Contents, Form, Incoming, Name, PcFile, To, ToPc};
use crate::fs::{
    self, Attributes, Damaged, Change, DateStamp, Device, Directories, Dos, Entry, Example, Filesystem, Found, Help, In, Kind, Only,
    Partition, Rules, SourceError, Unit, Unusable, WithAdvice, WithoutPath, WrongPath,
};
use crate::backend::Fault;
use crate::codes::DRIVE_COMMAND;

/// The help for a path that can be a pattern.
pub fn pattern_help(place: In) -> String {
    fs::help(Help::Pattern { place, first: false }).join("\n\n")
}

/// The same for a command that uses one file.
pub fn first_help(place: In) -> String {
    fs::help(Help::Pattern { place, first: true }).join("\n\n")
}

pub fn ls_help(place: In) -> String {
    fs::help(Help::Ls(place)).join("\n\n")
}

pub fn get_help(place: In) -> String {
    fs::help(Help::Get(place)).join("\n\n")
}

pub fn put_help() -> String {
    [fs::help(Help::Put), fs::help(Help::PutNotes)].concat().join("\n\n")
}

#[derive(Subcommand)]
pub enum FileCommand {
    /// Display a disk's partitions and volumes
    Info(InfoArgs),
    /// List a directory
    #[command(after_help = ls_help(In::Shell))]
    Ls(LsArgs),
    /// Copy from a disk to the PC
    #[command(after_help = get_help(In::Shell))]
    Get(GetArgs),
    /// Copy from the PC to a disk
    #[command(after_help = put_help())]
    Put(PutArgs),
    /// Copy a file or directory
    #[command(after_help = pattern_help(In::Shell))]
    Cp(CpArgs),
    /// Create a directory
    Mkdir(MkdirArgs),
    /// Delete a file or empty directory
    #[command(after_help = pattern_help(In::Shell))]
    Rm(RmArgs),
    /// Move or rename a file or directory
    Mv(MvArgs),
    /// Write a file to standard output
    #[command(after_help = first_help(In::Shell))]
    Type(FileArgs),
    #[command(about = fs::about("validate"))]
    Validate,
}

impl CpArgs {
    pub fn paths(&self) -> [&str; 2] {
        [&self.from, &self.to]
    }
}

impl FileCommand {
    /// The command's paths on the disk.
    pub fn paths(&self) -> Vec<&str> {
        match self {
            FileCommand::Info(_) | FileCommand::Validate => vec![],
            FileCommand::Ls(a) => a.path.as_deref().into_iter().collect(),
            FileCommand::Get(a) => vec![&a.path],
            FileCommand::Put(a) => a.path.as_deref().into_iter().collect(),
            FileCommand::Cp(a) => a.paths().to_vec(),
            FileCommand::Mkdir(a) => vec![&a.path],
            FileCommand::Rm(a) => vec![&a.path],
            FileCommand::Mv(a) => vec![&a.from, &a.to],
            FileCommand::Type(a) => vec![&a.path],
        }
    }
}

#[derive(Args)]
pub struct InfoArgs {
    /// Display each volume's free space
    #[arg(long)]
    free: bool,
}

#[derive(Args)]
pub struct LsArgs {
    #[arg(help = fs::example("Path on the disk, for example {} [default: the current directory]", Example::Directory, &[]))]
    path: Option<String>,
}

#[derive(Args)]
pub struct MkdirArgs {
    #[command(flatten)]
    own: Own<options::Mkdir>,
    #[arg(help = fs::example("Path on the disk, for example {}", Example::NewDirectory, &[]))]
    path: String,
}

#[derive(Args)]
pub struct FileArgs {
    #[command(flatten)]
    own: Own<options::Type>,
    #[arg(help = fs::example("File on the disk, for example {}", Example::Text, &[]))]
    path: String,
}

#[derive(Args)]
pub struct GetArgs {
    /// Copy directories recursively
    #[arg(short = 'r')]
    recursive: bool,
    /// Answer yes to every question
    #[arg(long)]
    yes: bool,
    #[command(flatten)]
    own: Own<options::Get>,
    #[arg(help = fs::example("Path on the disk, for example {}", Example::File, &[]))]
    path: String,
    /// PC file or directory [default: the current directory]
    pc: Option<PathBuf>,
}

#[derive(Args)]
pub struct PutArgs {
    /// Copy directories recursively
    #[arg(short = 'r')]
    recursive: bool,
    /// Answer yes to every question
    #[arg(long)]
    yes: bool,
    /// Replace locked, delete-protected or write-protected files
    #[arg(long)]
    force: bool,
    #[command(flatten)]
    own: Own<options::Put>,
    /// PC file or directory
    pc: PathBuf,
    #[arg(help = fs::example("File or directory on the disk, for example {} [default: the current directory]", Example::Directory, &[]))]
    path: Option<String>,
}

#[derive(Args)]
pub struct CpArgs {
    /// Copy directories recursively
    #[arg(short = 'r')]
    recursive: bool,
    /// Answer yes to every question
    #[arg(long)]
    yes: bool,
    /// Replace locked, delete-protected or write-protected files
    #[arg(long)]
    force: bool,
    #[arg(help = fs::example("Source path, for example {}", Example::From, &[]))]
    from: String,
    #[arg(help = fs::example("Destination path, for example {}", Example::To, &[]))]
    to: String,
}

#[derive(Args)]
pub struct RmArgs {
    /// Answer yes to every question
    #[arg(long)]
    yes: bool,
    /// Delete a file even if it is locked or delete-protected
    #[arg(long)]
    force: bool,
    #[arg(help = fs::example("Path on the disk, for example {}", Example::File, &[]))]
    path: String,
}

#[derive(Args)]
pub struct MvArgs {
    /// Answer yes to every question
    #[arg(long)]
    yes: bool,
    /// Replace locked, delete-protected or write-protected files
    #[arg(long)]
    force: bool,
    /// Source path
    from: String,
    /// Destination path
    to: String,
}

/// A path on one partition.
#[derive(Clone)]
pub struct Loc {
    part: usize,
    path: Vec<String>,
    /// The path as the user typed it, when it started with a device or volume
    /// name. Messages display it in the user's spelling.
    shown: Option<String>,
}

impl Loc {
    fn names(&self) -> Vec<&str> {
        self.path.iter().map(String::as_str).collect()
    }

    fn parent(&self) -> &[String] {
        self.path.split_last().map_or(&[], |(_, dirs)| dirs)
    }

    /// The directory `levels` above.
    fn above(&self, levels: usize) -> Loc {
        let mut l = self.clone();
        l.path.truncate(self.path.len() - levels);
        for _ in 0..levels {
            l.shown = l.shown.map(|s| {
                let s = s.trim_end_matches('/');
                s[..s.rfind(['/', ':']).map_or(0, |at| at + s[at..].starts_with(':') as usize)].to_string()
            });
        }
        l
    }

    fn unshown(mut self) -> Loc {
        self.shown = None;
        self
    }

    /// The entry called `name` in this directory, which messages display as
    /// `shown`.
    fn child(&self, name: &str, shown: &str) -> Loc {
        let mut l = self.clone();
        l.path.push(name.to_string());
        l.shown = self.shown.as_ref().map(|s| join(s, shown));
        l
    }
}

fn join(path: &str, name: &str) -> String {
    let separator = if path.is_empty() || path.ends_with([':', '/']) { "" } else { "/" };
    format!("{path}{separator}{name}")
}

fn io_msg(e: &io::Error) -> String {
    match e.kind() {
        io::ErrorKind::Interrupted => "stopped".into(),
        _ => text::os(e),
    }
}

/// Whether the error is the end of the session, whose reason is the entire
/// message.
fn session_ended(e: &io::Error) -> bool {
    e.kind() == io::ErrorKind::NotConnected
}

pub struct Session {
    disk: Arc<Disk>,
    /// None for a disk with no volume.
    dos: Option<&'static dyn Dos>,
    /// The partition table as `info` displays it. None for a disk without one.
    table: Option<String>,
    parts: Vec<Partition>,
    /// `Medium::contents` when the disk was opened or last changed.
    contents: Option<Option<Vec<u8>>>,
    /// The reason a floppy disk has no volume. None when it has one.
    no_volume: Option<String>,
    write_protected: bool,
    volumes: Vec<Option<Result<Box<dyn Filesystem>, String>>>,
    cwd: Option<Loc>,
    yes: bool,
    editor: Option<DefaultEditor>,
    /// The directories that a command is inside while it copies a tree.
    inside: Vec<u32>,
    /// Set while `rm` runs.
    deleting: bool,
}

/// `message` about `path`. A path that ends in a colon, for example `DH0:`,
/// doesn't get a second one.
fn label(path: &str, message: &str) -> String {
    if path.ends_with(':') {
        format!("{path} {message}")
    } else {
        format!("{path}: {message}")
    }
}


/// The device name of a disk without partitions.
pub fn floppy_name(disk: &Disk) -> String {
    // A drive that a card controls can have a floppy disk too.
    if let Some(d) = disk.drive().filter(|d| d.is_block()) {
        return d.name;
    }
    match disk.layout().and_then(|l| fs::of(&l)) {
        Some(dos) => dos.name(disk),
        None => disk.floppy().unwrap_or(disk.source()).to_string(),
    }
}

fn contents(disk: &Disk) -> Option<Option<Vec<u8>>> {
    disk.layout().and_then(|l| drive::of(&l)?.marks).map(|read| read(disk))
}

impl Session {
    /// Opens a session for a single command, which fails if a floppy disk
    /// has no volume.
    pub fn open(disk: Arc<Disk>) -> Result<Self, String> {
        let s = Self::load_new(disk)?;
        if let Some(why) = &s.no_volume {
            return Err(why.clone());
        }
        Ok(s)
    }

    /// Opens a session for the shell, which starts on a floppy disk with no
    /// volume as it does when the disk is taken out mid-session.
    pub fn open_shell(disk: Arc<Disk>) -> Result<Self, String> {
        let s = Self::load_new(disk)?;
        if let Some(why) = &s.no_volume {
            println!("{why}");
        }
        Ok(s)
    }

    fn load_new(disk: Arc<Disk>) -> Result<Self, String> {
        let mut s = Self {
            disk,
            dos: None,
            table: None,
            parts: Vec::new(),
            contents: None,
            no_volume: None,
            write_protected: false,
            volumes: Vec::new(),
            cwd: None,
            inside: Vec::new(),
            deleting: false,
            yes: false,
            editor: None,
        };
        s.load()?;
        Ok(s)
    }

    /// Finds the disk's volumes, and discards every one opened before.
    fn load(&mut self) -> Result<(), String> {
        self.dos = None;
        self.table = None;
        self.parts.clear();
        self.volumes.clear();
        self.cwd = None;
        self.no_volume = None;
        let media = self.disk.media().map_err(|e| crate::floppy::fail(&self.disk, &e))?;
        self.write_protected = media.write_protected;
        if !media.present {
            self.no_volume = Some(format!("{}: no disk", floppy_name(&self.disk)));
            return Ok(());
        }
        self.contents = contents(&self.disk);
        match fs::find(&self.disk, &media).map_err(|e| self.table_error(&e))? {
            Some((dos, Found::Volumes { table, partitions })) => {
                self.volumes = partitions.iter().map(|_| None).collect();
                (self.dos, self.table, self.parts) = (dos, table, partitions);
                Ok(())
            }
            Some((_, Found::NoVolume(why))) => {
                self.no_volume = Some(why);
                Ok(())
            }
            Some((_, Found::Unusable(why))) => Err(why),
            None => Err(match image::for_size(self.disk.size()).filter(|_| self.disk.drive().is_none()) {
                // An image file whose extension isn't that of the disk it is.
                Some(f) => format!("{}: {}", self.disk.source(), f.extension_required()),
                None => format!("{}: no partition table\nUse or-dm format to erase the disk and partition it.", self.disk.source()),
            }),
        }
    }

    /// The name of the disk in messages.
    fn name(&self) -> String {
        self.dos.map_or_else(|| floppy_name(&self.disk), |d| d.name(&self.disk))
    }

    fn need_device(&self, text: &str) -> String {
        let dos = self.dos.or_else(|| self.disk.layout().and_then(|l| fs::of(&l)));
        let example = dos.map_or_else(|| format!("{}:", self.name()), |d| d.start(&self.parts));
        label(text, &format!("path must start with a device or volume name, for example {example}"))
    }

    /// The message for a failure that isn't about one path. A disk change, a
    /// missing disk or a drive failure is reported against the drive.
    fn message(&self, e: &io::Error) -> String {
        match Fault::of(e) {
            Some(f @ (Fault::NoMedia | Fault::MediaChanged | Fault::WriteProtected | Fault::DosVersion { .. })) => {
                format!("{}: {f}", self.name())
            }
            _ => io_msg(e),
        }
    }

    /// The message for a failure to read the partition table: a damaged table
    /// is reported against the disk.
    fn table_error(&self, e: &io::Error) -> String {
        if e.kind() == io::ErrorKind::InvalidData && Fault::of(e).is_none() {
            format!("{}: {e}", self.disk.source())
        } else {
            self.message(e)
        }
    }

    /// For a floppy drive, checks whether the disk has changed since the last
    /// command. If it has, the session moves to the new disk's root.
    pub fn refresh(&mut self) -> Result<(), String> {
        if self.disk.floppy().is_none() {
            return Ok(());
        }
        if self.disk.supports(DRIVE_COMMAND) {
            if self.disk.take_changed() {
                return self.new_disk();
            }
            if !self.disk.disk_changed().map_err(|e| self.message(&e))? {
                return Ok(());
            }
            return self.new_disk();
        }
        // The drive doesn't report that its disk was changed.
        if self.contents.is_some() {
            if self.disk.take_changed() {
                return self.new_disk();
            }
            self.disk.forget();
            return if contents(&self.disk) == self.contents { Ok(()) } else { self.new_disk() };
        }
        let m = self.disk.media();
        if !self.disk.take_changed() {
            if let Ok(m) = m {
                self.write_protected = m.write_protected;
            }
            return Ok(());
        }
        self.new_disk()
    }

    /// Moves the session to the root of the disk now in a floppy drive.
    fn new_disk(&mut self) -> Result<(), String> {
        self.load()?;
        let name = self.name();
        match self.no_volume.clone() {
            Some(why) => println!("{why}"),
            None => {
                self.start_at_first_volume();
                match self.volume_name(0) {
                    Some(v) => println!("{name}: disk changed (Volume: {v})"),
                    None => println!("{name}: disk changed"),
                }
            }
        }
        Ok(())
    }

    /// Answers yes to every question for the rest of the session.
    pub fn answer_yes(&mut self) {
        self.yes = true;
    }

    pub fn disk(&self) -> &Disk {
        &self.disk
    }

    pub fn editor(&mut self) -> Result<&mut DefaultEditor, String> {
        if self.editor.is_none() {
            self.editor = Some(DefaultEditor::new().map_err(|e| e.to_string())?);
        }
        Ok(self.editor.as_mut().unwrap())
    }

    /// Prompts for yes or no. Ctrl-C stops the command.
    fn ask(&mut self, yes: bool, question: &str) -> Result<bool, String> {
        if yes || self.yes {
            return Ok(true);
        }
        match self.editor()?.readline(&format!("{question} [y/N] ")) {
            Ok(a) => Ok(matches!(a.trim().to_ascii_lowercase().as_str(), "y" | "yes")),
            Err(ReadlineError::Eof) => Ok(false),
            Err(ReadlineError::Interrupted) => Err(text::CANCELLED.into()),
            Err(e) => Err(e.to_string()),
        }
    }

    fn fs(&mut self, part: usize) -> Result<&mut dyn Filesystem, String> {
        if self.volumes[part].is_none() {
            let p = &self.parts[part];
            if p.first_byte + p.bytes > self.disk.size() {
                return Err(format!("{}: the partition extends beyond the end of the disk", p.name));
            }
            let mut dev = Device::new(self.disk.clone(), p.first_byte, p.bytes, p.block_size as usize, p.reserved);
            dev.name = p.name.clone();
            let opened = (p.open)(dev);
            let r = opened.map_err(|e| match session_ended(&e) {
                true => e.to_string(),
                false => match self.message(&e) {
                    // The drive of a floppy disk is its one partition.
                    m if m.starts_with(&format!("{}: ", p.name)) => m,
                    m => format!("{}: {m}", p.name),
                },
            });
            self.volumes[part] = Some(r);
        }
        match self.volumes[part].as_mut().unwrap() {
            Ok(f) => {
                f.end_loops(self.deleting);
                Ok(f.as_mut())
            }
            Err(e) => Err(e.clone()),
        }
    }

    /// The first partition's volume name, if it has a volume that opens.
    pub fn first_volume_name(&mut self) -> Option<String> {
        if self.parts.is_empty() { None } else { self.volume_name(0) }
    }

    fn volume_name(&mut self, part: usize) -> Option<String> {
        self.fs(part).ok()?.volume().ok().map(|v| v.name)
    }

    /// The path as the user would type it, for example `Work:Test/large.bin`.
    pub fn display(&mut self, l: &Loc) -> String {
        if let Some(shown) = &l.shown {
            return shown.clone();
        }
        let volume = self.fs(l.part).ok().and_then(|f| f.volume().ok()).filter(|v| v.starts_path);
        let prefix = volume.map_or_else(|| self.parts[l.part].name.clone(), |v| v.name);
        let names: Vec<String> = l.path.iter().map(|n| self.shown_name(l.part, n)).collect();
        format!("{prefix}:{}", names.join("/"))
    }

    pub fn prompt(&mut self) -> String {
        match self.cwd.clone() {
            Some(l) => format!("{}> ", self.display(&l)),
            None if self.table.is_none() => format!("{}:> ", self.name()),
            None => "> ".into(),
        }
    }

    /// Starts the shell at the root of the first partition that opens.
    pub fn start_at_first_volume(&mut self) {
        self.cwd = (0..self.parts.len())
            .find(|&p| self.fs(p).is_ok())
            .map(|part| Loc { part, path: Vec::new(), shown: None });
    }

    fn partition(&mut self, name: &str) -> Result<usize, String> {
        if let Some(why) = &self.no_volume {
            return Err(why.clone());
        }
        let want = name.to_lowercase();
        if let Some(p) = self.parts.iter().position(|p| p.name.to_lowercase() == want) {
            return Ok(p);
        }
        let found: Vec<usize> = (0..self.parts.len())
            .filter(|&p| {
                let volume = self.volume_name(p);
                volume.is_some_and(|v| v.to_lowercase() == want || self.fs(p).is_ok_and(|f| f.is_volume(&v, name)))
            })
            .collect();
        match found[..] {
            [p] => Ok(p),
            [] => Err(format!("{name}: no such device or volume")),
            _ => Err(format!(
                "{name}: more than one partition has this volume name. Use one of {}",
                found
                    .iter()
                    .map(|&p| format!("{}:", self.parts[p].name))
                    .collect::<Vec<_>>()
                    .join(", ")
            )),
        }
    }

    /// Parses a path on the disk. A device's or a volume's name and a colon start at its
    /// root, `:` at the current volume's root and anything else at the current directory.
    pub fn resolve(&mut self, text: &str) -> Result<Loc, String> {
        let (loc, rest) = self.start(text)?;
        let path = match self.fs(loc.part) {
            Ok(f) => f.path(&loc.names(), rest),
            // The command fails with the reason that it doesn't open.
            Err(_) => fs::split(&loc.names(), rest),
        };
        let path = path.map_err(|e| self.wrong_path(&loc, text, e))?;
        Ok(Loc { path, ..loc })
    }

    fn wrong_path(&mut self, start: &Loc, text: &str, why: WrongPath) -> String {
        match why {
            WrongPath::AboveRoot => format!("{text}: goes above the root"),
            WrongPath::Name { dir, typed, error } => {
                let dir = Loc { path: dir, ..start.clone() };
                let shown = start.shown.clone().unwrap_or_else(|| join(&self.display(&dir), &typed));
                label(&shown, &io_msg(&error))
            }
            WrongPath::At { path, error } => self.fail(&Loc { path, ..start.clone() }, &error),
        }
    }

    /// Where a path starts, and the rest of it.
    fn start<'t>(&mut self, text: &'t str) -> Result<(Loc, &'t str), String> {
        // A drive in a unit with two has a name with a colon in it.
        if let Some((unit, Some(_))) = self.disk.floppy().map(pipe::unit)
            && let Some((number, rest)) = pipe::in_unit(unit, text)
        {
            let number = number.ok_or_else(|| pipe::dual_drive(unit))?;
            let drive = format!("{unit}:{number}");
            let shown = if text == drive { format!("{text}:") } else { text.to_string() };
            let part = self.partition(&drive)?;
            return Ok((Loc { part, path: Vec::new(), shown: Some(shown) }, rest));
        }
        Ok(match text.split_once(':') {
            Some((dev, rest)) => {
                let part = if dev.is_empty() {
                    self.cwd.as_ref().map(|c| c.part).ok_or_else(|| self.need_device(text))?
                } else {
                    self.partition(dev)?
                };
                let shown = (!dev.is_empty()).then(|| text.to_string());
                (Loc { part, path: Vec::new(), shown }, rest)
            }
            None => (
                self.cwd.clone().ok_or_else(|| self.need_device(text))?.unshown(),
                text,
            ),
        })
    }

    /// The files a path selects when it ends in a pattern. None for any other
    /// path, and for one on a disk whose names can contain `*` and `?`.
    fn select(&mut self, text: &str) -> Result<Option<Vec<(Loc, Entry)>>, String> {
        let Some((dir, pattern)) = self.pattern(text)? else {
            return Ok(None);
        };
        let names = dir.names();
        let found = self.fs(dir.part)?.patterns().expect("the path has a pattern").select(&names, pattern);
        let found = found.map_err(|e| self.damaged_directory(&dir, &e).unwrap_or_else(|| self.fail_as(text, &e)))?;
        if found.is_empty() {
            return Err(label(text, "not found"));
        }
        Ok(Some(found.into_iter().map(|e| (self.child(&dir, &e.name), e)).collect()))
    }

    /// The directory and the pattern of a path that ends in one.
    fn pattern<'t>(&mut self, text: &'t str) -> Result<Option<(Loc, &'t str)>, String> {
        let (loc, rest) = self.start(text)?;
        let Ok(Some(patterns)) = self.fs(loc.part).map(|f| f.patterns()) else { return Ok(None) };
        let found = patterns.pattern(&loc.names(), rest).map_err(|e| self.wrong_path(&loc, text, e))?;
        Ok(found.map(|(path, at)| {
            // A selected file is displayed with the text typed before the pattern.
            let before = text.len() - rest.len() + at;
            let shown = loc.shown.is_some().then(|| text[..before].to_string());
            (Loc { path, shown, ..loc }, &rest[at..])
        }))
    }

    /// The file a path is, or the first one it selects.
    fn first(&mut self, text: &str) -> Result<Loc, String> {
        match self.select(text)? {
            Some(found) => Ok(found.into_iter().next().expect("a file it selects").0),
            None => self.resolve(text),
        }
    }

    /// The message for a failure about a path as it was typed.
    fn fail_as(&self, text: &str, e: &io::Error) -> String {
        if Fault::of(e).is_some() || session_ended(e) { self.message(e) } else { label(text, &io_msg(e)) }
    }

    /// The entry in a directory for a name as it was typed: the
    /// one on the disk, or a new one. Messages display it as `shown`.
    fn on_disk(&mut self, dir: &Loc, typed: &str, shown: Option<String>) -> Result<Loc, String> {
        let names = dir.names();
        match self.fs(dir.part)?.on_disk(&names, typed) {
            Ok(name) => {
                let mut l = dir.child(&name, "");
                l.shown = shown;
                Ok(l)
            }
            Err(e) if e.kind() == io::ErrorKind::InvalidInput => {
                let shown = shown.unwrap_or_else(|| join(&self.display(dir), typed));
                Err(label(&shown, &io_msg(&e)))
            }
            Err(e) => Err(self.fail(dir, &e)),
        }
    }

    /// A name on the disk as messages display it.
    fn shown_name(&mut self, part: usize, name: &str) -> String {
        self.fs(part).map_or_else(|_| name.to_string(), |f| f.shown(name))
    }

    fn child(&mut self, dir: &Loc, name: &str) -> Loc {
        let shown = self.shown_name(dir.part, name);
        dir.child(name, &shown)
    }

    /// The place in the directory `dir` for a file or directory with a name that the disk may
    /// not be able to have.
    fn new_child(&mut self, dir: &Loc, name: &str) -> Result<Loc, String> {
        self.on_disk(dir, name, dir.shown.as_ref().map(|s| join(s, name)))
    }

    /// Those of a volume that doesn't open make no difference, because every command fails.
    fn rules(&mut self, part: usize) -> Rules {
        self.fs(part).map_or(Rules { form: "", keeps_order: true, directories: Directories::Any }, |f| f.rules())
    }

    /// Whether the names of `path` begin with those of `start`, on the same volume.
    fn starts_with(&mut self, path: &Loc, start: &Loc) -> bool {
        let Ok(f) = self.fs(path.part) else { return false };
        path.path.len() >= start.path.len() && path.path.iter().zip(&start.path).all(|(a, b)| f.is_same(a, b))
    }

    fn stat(&mut self, l: &Loc) -> Result<Option<Entry>, String> {
        let names = l.names();
        match self.fs(l.part)?.stat(&names) {
            Ok(e) => Ok(Some(e)),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(self.fail(l, &e)),
        }
    }

    /// The path that the soft link at `l` leads to, or `l` if it isn't one.
    fn followed(&mut self, l: Loc) -> Result<Loc, String> {
        let names = l.names();
        match self.fs(l.part)?.follow(&names) {
            Ok(Some(path)) => Ok(Loc { path, ..l }),
            Ok(None) => Ok(l),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(l),
            Err(e) => Err(self.fail(&l, &e)),
        }
    }

    /// A source `e`, or for a soft link what it leads to, with the link's name.
    fn source_entry(&mut self, l: Loc, e: Entry) -> Result<(Loc, Entry), String> {
        if e.kind != Kind::SoftLink {
            return Ok((l, e));
        }
        let l = self.followed(l)?;
        let target = self.exists(&l)?;
        Ok((l, Entry { name: e.name, ..target }))
    }

    /// A destination and what is there. A link to a directory is one. A soft link to anything
    /// else is the destination itself, which AmigaDOS doesn't write through either.
    fn destination(&mut self, l: Loc) -> Result<(Loc, Option<Entry>), String> {
        let Some(e) = self.stat(&l)? else { return Ok((l, None)) };
        match e.kind {
            Kind::HardLink { dir: true } => Ok((l, Some(Entry { kind: Kind::Dir, ..e }))),
            Kind::SoftLink => {
                let names = l.names();
                let Ok(Some(path)) = self.fs(l.part)?.follow(&names) else { return Ok((l, Some(e))) };
                let target = Loc { path, ..l.clone() };
                match self.stat(&target)? {
                    Some(d) if matches!(d.kind, Kind::Dir | Kind::HardLink { dir: true }) => {
                        Ok((target, Some(Entry { kind: Kind::Dir, ..d })))
                    }
                    _ => Ok((l, Some(e))),
                }
            }
            _ => Ok((l, Some(e))),
        }
    }

    /// The message for a damaged directory on the volume `l` is on, which starts with its
    /// path as it was typed, when `l` is in it.
    fn damaged_directory(&mut self, l: &Loc, e: &io::Error) -> Option<String> {
        let path = Damaged::of(e)?.directory.as_ref()?;
        // What was typed, up to the directory's names.
        let shown = l.shown.as_ref().and_then(|s| {
            let (volume, rest) = s.split_at(s.rfind(':')? + 1);
            let names: Vec<&str> = rest.split('/').filter(|n| !n.is_empty()).take(path.len()).collect();
            Some(format!("{volume}{}", names.join("/")))
        });
        let directory = Loc { part: l.part, path: path.clone(), shown };
        Some(self.about(&directory, &io_msg(e)))
    }

    fn fail(&mut self, l: &Loc, e: &io::Error) -> String {
        if let Some(message) = self.damaged_directory(l, e) {
            message
        } else if Fault::of(e).is_some() || session_ended(e) {
            self.message(e)
        } else if is::<WithoutPath>(e) {
            io_msg(e)
        } else {
            self.about(l, &io_msg(e))
        }
    }

    fn about(&mut self, l: &Loc, message: &str) -> String {
        label(&self.display(l), message)
    }

    fn exists(&mut self, l: &Loc) -> Result<Entry, String> {
        match self.stat(l)? {
            Some(e) => Ok(e),
            None => Err(self.about(l, "not found")),
        }
    }

    pub fn run(&mut self, cmd: &FileCommand) -> Result<(), String> {
        let changes = matches!(
            cmd,
            FileCommand::Put(_)
                | FileCommand::Cp(_)
                | FileCommand::Mkdir(_)
                | FileCommand::Rm(_)
                | FileCommand::Mv(_)
                | FileCommand::Validate
        );
        self.inside.clear();
        if changes && self.write_protected {
            return Err(format!("{}: write-protected", self.name()));
        }
        let mut r = self.run_command(cmd);
        if changes && r.is_ok() {
            r = self.disk.check_disk().map_err(|e| self.message(&e));
        }
        if changes {
            self.contents = contents(&self.disk);
        }
        match (&r, cmd) {
            (Err(_), FileCommand::Get(_) | FileCommand::Put(_) | FileCommand::Cp(_)) if stop::requested() => Err("Copy aborted.".into()),
            (Err(_), FileCommand::Rm(_)) if stop::requested() => Err("Delete aborted.".into()),
            (Err(_), FileCommand::Validate) if stop::requested() => Err("Validate aborted.".into()),
            (Err(_), FileCommand::Info(_)) if stop::requested() => Err(String::new()),
            _ => r,
        }
    }

    /// Fails for an option that the disk's DOS doesn't have.
    fn check_options(&self, cmd: &FileCommand) -> Result<(), String> {
        let typed: &Typed = match cmd {
            FileCommand::Get(a) => &a.own,
            FileCommand::Put(a) => &a.own,
            FileCommand::Mkdir(a) => &a.own,
            FileCommand::Type(a) => &a.own,
            _ => return Ok(()),
        };
        match &self.no_volume {
            // The kind of disk isn't known.
            Some(why) if typed.first().is_some() => Err(why.clone()),
            _ => typed.check(self.dos),
        }
    }

    fn run_command(&mut self, cmd: &FileCommand) -> Result<(), String> {
        self.check_options(cmd)?;
        match cmd {
            FileCommand::Info(a) => self.info(a.free),
            FileCommand::Ls(a) => self.ls(a.path.as_deref()),
            FileCommand::Get(a) => self.get(a),
            FileCommand::Put(a) => self.put(a),
            FileCommand::Cp(a) => self.cp(None, a),
            FileCommand::Mkdir(a) => {
                let l = self.resolve(&a.path)?;
                let attributes = self.new_directory(l.part, &a.own)?;
                let names = l.names();
                let r = self.fs(l.part)?.mkdir(&names, &attributes);
                r.map_err(|e| match e.get_ref().and_then(|e| e.downcast_ref()) {
                    Some(WithAdvice(_, advice)) => format!("{}\n{advice}", self.fail(&l, &e)),
                    None => self.fail_new(&l, &e),
                })
            }
            FileCommand::Rm(a) => self.rm(a),
            FileCommand::Mv(a) => self.mv(a),
            FileCommand::Type(a) => self.type_file(a),
            FileCommand::Validate => self.validate(),
        }
    }

    /// A path has the drive's name, as none was typed.
    fn validate(&mut self) -> Result<(), String> {
        if let Some(why) = &self.no_volume {
            return Err(why.clone());
        }
        fs::check_command("validate", self.dos)?;
        let shown = format!("{}:", self.parts[0].name);
        let r = self.fs(0)?.validate();
        r.map_err(|(path, e)| {
            let disk = Loc { part: 0, path: Vec::new(), shown: Some(shown) };
            let file = path.iter().fold(disk, |dir, name| self.child(&dir, name));
            self.fail(&file, &e)
        })
    }

    fn type_file(&mut self, a: &FileArgs) -> Result<(), String> {
        let l = self.first(&a.path)?;
        let l = self.followed(l)?;
        let text = match a.own.first() {
            Some(_) => {
                let e = self.exists(&l)?;
                self.text(&l, &e, &a.own)?
            }
            None => None,
        };
        let names = l.names();
        let mut out = TextOut { to: io::stdout().lock(), text };
        let r = self.fs(l.part)?.read(&names, &mut out).and_then(|_| out.flush());
        r.map_err(|e| self.fail(&l, &e))
    }

    /// The conversion of a file to PC text. Fails for one that isn't text.
    fn text(&mut self, l: &Loc, e: &Entry, options: &Typed) -> Result<Option<ToPc>, String> {
        self.fs(l.part)?.text(e, options).map_err(|why| self.about(l, &why))
    }

    /// The error for a file that `get` can't copy as it has no contents. A partition
    /// without a directory can be copied only with the entire disk.
    fn not_copied(&mut self, l: &Loc, why: Unusable) -> String {
        let e = self.about(l, why.error);
        match why.in_image && self.disk.floppy().is_some() {
            true => format!("{e}\nUse read-disk to copy the entire disk"),
            false => e,
        }
    }

    fn new_directory(&mut self, part: usize, options: &Typed) -> Result<Attributes, String> {
        self.fs(part)?.new_directory(options).map_err(|e| match e.kind() {
            io::ErrorKind::Unsupported => format!("{}: {e}", self.parts[part].name),
            _ => e.to_string(),
        })
    }

    pub fn cd(&mut self, path: Option<&str>) -> Result<(), String> {
        let Some(path) = path else {
            println!("{}", self.prompt().trim_end_matches("> "));
            return Ok(());
        };
        let l = self.first(path)?;
        match self.exists(&l)?.kind {
            Kind::Dir => {
                self.cwd = Some(l);
                Ok(())
            }
            _ => Err(format!("{}: not a directory", self.display(&l))),
        }
    }

    fn info(&mut self, free: bool) -> Result<(), String> {
        if let Some(why) = &self.no_volume {
            return Err(why.clone());
        }
        if let Some(table) = &self.table {
            println!("{table}");
        }
        for part in 0..self.parts.len() {
            let p = &self.parts[part];
            let head = format!("{:<6} {:>10}  ", p.name, size(p.bytes));
            let bootable = if p.bootable { ", bootable" } else { "" };
            let own = p.filesystem.clone();
            let line = match self.fs(part) {
                Ok(f) => {
                    let v = f.volume().map_err(|e| io_msg(&e))?;
                    let mut line = format!("{head}{}{bootable}, volume {}", v.filesystem.unwrap_or(own), v.name);
                    if let Some(id) = v.id {
                        line += &format!(", ID {id}");
                    }
                    if free {
                        let n = f.free_blocks();
                        let n = n.map_err(|e| self.fail_as(&format!("{}:", self.parts[part].name), &e))?;
                        let s = if n == 1 { "" } else { "s" };
                        line += &match v.unit {
                            Unit::Bytes => format!(", {} free", size(n * v.block_size as u64)),
                            Unit::Blocks => format!(", {n} block{s} free"),
                            Unit::Sectors => format!(", {n} sector{s} free"),
                        };
                    }
                    line
                }
                Err(e) => format!("{head}{own}{bootable}, {}", e.split_once(": ").map_or(e.as_str(), |x| x.1)),
            };
            println!("{line}");
        }
        Ok(())
    }

    fn ls(&mut self, path: Option<&str>) -> Result<(), String> {
        if let Some(p) = path
            && let Some((dir, pattern)) = self.pattern(p)?
        {
            let lines = self.program(&dir, Only::Pattern(pattern));
            let lines = lines.map_err(|e| self.damaged_directory(&dir, &e).unwrap_or_else(|| self.fail_as(p, &e)))?;
            return display(&lines);
        }
        let l = match path {
            Some(p) => self.resolve(p)?,
            None => match &self.cwd {
                Some(l) => l.clone(),
                // No volume opened, so the disk's own error contains the reason.
                None if let Some(why) = &self.no_volume => return Err(why.clone()),
                None if self.parts.is_empty() => return Ok(()),
                None => match (0..self.parts.len()).find(|&p| self.fs(p).is_ok()) {
                    Some(part) => Loc { part, path: Vec::new(), shown: None },
                    None => return Err(self.fs(0).err().unwrap_or_default()),
                },
            },
        };
        let lines = self.listing(&l, path.unwrap_or_default(), Local::now().date_naive())?;
        display(&lines)
    }

    /// The lines the disk's own system displays for a directory, or some of its files.
    fn program(&mut self, dir: &Loc, only: Only) -> io::Result<Vec<String>> {
        self.lines(dir, only, "", Default::default())
    }

    fn lines(&mut self, dir: &Loc, only: Only, typed: &str, today: NaiveDate) -> io::Result<Vec<String>> {
        let names = dir.names();
        self.fs(dir.part).map_err(io::Error::other)?.listing(&names, only, typed, today)
    }

    /// A listing of a directory or file, typed as `typed`, as the disk's own
    /// system displays it. `today` is the date of the machine it is on.
    fn listing(&mut self, l: &Loc, typed: &str, today: NaiveDate) -> Result<Vec<String>, String> {
        let e = self.exists(l)?;
        let mut dir = l.clone();
        let name = if e.kind == Kind::Dir { None } else { dir.path.pop() };
        let only = name.as_deref().map_or(Only::All, Only::Name);
        self.lines(&dir, only, typed, today).map_err(|e| self.fail(l, &e))
    }

    /// Sorts a directory by name, unless its order is part of what is on the disk.
    fn sort(&mut self, part: usize, entries: &mut [Entry]) {
        if !self.rules(part).keeps_order {
            entries.sort_by_key(|e| e.name.to_lowercase());
        }
    }

    fn get(&mut self, a: &GetArgs) -> Result<(), String> {
        let options: &Typed = &a.own;
        let (dir, chosen) = match &a.pc {
            None => (Path::new(""), None),
            Some(p) if p.is_dir() => (p.as_path(), None),
            Some(p) => (Path::new(""), Some(p.as_path())),
        };
        let mut taken = HashSet::new();
        let (src, e) = match self.select(&a.path)? {
            Some(found) if found.len() > 1 => {
                if let Some(p) = chosen {
                    return Err(format!("{}: not a directory", p.display()));
                }
                return self.get_entries(found, dir, a.yes, a.recursive, options, &mut taken);
            }
            Some(mut found) => found.remove(0),
            None => {
                let src = self.resolve(&a.path)?;
                let e = self.exists(&src)?;
                (src, e)
            }
        };
        let (src, e) = self.source_entry(src, e)?;
        match e.kind {
            Kind::Dir if !a.recursive => Err(self.about(&src, "is a directory\nUse get -r to copy it")),
            Kind::Dir => {
                let dest = match chosen {
                    Some(p) => p.to_path_buf(),
                    None => dir.join(self.fs(src.part)?.pc_directory(&e.name)),
                };
                self.get_dir(&src, &dest, a.yes, options, &mut taken)
            }
            Kind::SoftLink => unreachable!("followed"),
            Kind::File | Kind::HardLink { .. } => {
                if let Some(why) = e.not_copied() {
                    return Err(self.not_copied(&src, why));
                }
                self.text(&src, &e, options)?;
                let to = match chosen {
                    Some(p) => {
                        let to = self.fs(src.part)?.to_pc(&e, To::Chosen(p), options, &mut taken);
                        to.map_err(|why| self.about(&src, &why))?
                    }
                    None => self.fs(src.part)?.to_pc(&e, To::Directory(dir), options, &mut taken)?,
                };
                self.get_file(&src, &to.expect("the first file"), &e, a.yes)
            }
        }
    }

    fn get_file(&mut self, src: &Loc, to: &PcFile, e: &Entry, yes: bool) -> Result<(), String> {
        let dest = &to.path;
        if dest.is_dir() {
            return Err(format!("{}: is a directory", dest.display()));
        }
        if dest.exists() && !self.ask(yes, &format!("Replace {}?", dest.display()))? {
            println!("Skipped {}", dest.display());
            return Ok(());
        }
        let file = File::create(dest).map_err(|err| format!("{}: {}", dest.display(), text::os(&err)))?;
        let mut progress = Progress::new(&self.shown_name(src.part, &e.name), e.size);
        let names = src.names();
        let r = match &to.form {
            Form::Whole(form) => {
                let mut contents = Vec::new();
                let mut w = Counted { inner: &mut contents, progress: &mut progress };
                let r = self.fs(src.part)?.read(&names, &mut w);
                r.and_then(|_| (&file).write_all(&form(&contents)))
            }
            Form::After(header, text) => {
                let mut w = Counted {
                    inner: TextOut { to: BufWriter::new(&file), text: *text },
                    progress: &mut progress,
                };
                let fs = self.fs(src.part)?;
                let headed = w.inner.to.write_all(header);
                headed.and_then(|_| fs.read(&names, &mut w)).and_then(|_| w.inner.flush())
            }
        };
        if let Err(err) = r {
            drop(file);
            let _ = std::fs::remove_file(dest);
            progress.end();
            return Err(self.fail(src, &err));
        }
        progress.end();
        if let Some(t) = e.attributes.date().and_then(DateStamp::to_system_time) {
            file.set_modified(t).map_err(|err| format!("{}: {}", dest.display(), text::os(&err)))?;
        }
        Ok(())
    }

    /// `taken` has the PC files already written, in lower case.
    fn get_dir(
        &mut self,
        src: &Loc,
        dest: &Path,
        yes: bool,
        options: &Typed,
        taken: &mut HashSet<PathBuf>,
    ) -> Result<(), String> {
        self.enter(src)?;
        if dest.exists() && !dest.is_dir() {
            return Err(format!("{}: not a directory", dest.display()));
        }
        std::fs::create_dir_all(dest).map_err(|e| format!("{}: {}", dest.display(), text::os(&e)))?;
        let names = src.names();
        let r = self.fs(src.part)?.list(&names);
        let mut entries = r.map_err(|e| self.fail(src, &e))?;
        self.sort(src.part, &mut entries);
        let entries = entries.into_iter().map(|e| (self.child(src, &e.name), e)).collect();
        self.get_entries(entries, dest, yes, true, options, taken)?;
        self.inside.pop();
        Ok(())
    }

    /// Goes into the directory `dir` to copy what is in it.
    fn enter(&mut self, dir: &Loc) -> Result<(), String> {
        let names = dir.names();
        let id = self.fs(dir.part)?.directory_id(&names).map_err(|e| self.fail(dir, &e))?;
        if self.inside.contains(&id) {
            let e = io::Error::new(io::ErrorKind::InvalidData, "the directory is damaged");
            return Err(self.fail(dir, &e));
        }
        self.inside.push(id);
        Ok(())
    }

    /// Copies files to the PC directory `dest`. Directories are copied if
    /// `recursive` is set.
    fn get_entries(
        &mut self,
        entries: Vec<(Loc, Entry)>,
        dest: &Path,
        yes: bool,
        recursive: bool,
        options: &Typed,
        taken: &mut HashSet<PathBuf>,
    ) -> Result<(), String> {
        for (child, e) in entries {
            stop::check().map_err(|e| io_msg(&e))?;
            if let Some(why) = e.not_copied() {
                println!("Skipped {}: {}", self.display(&child), why.skipped);
                continue;
            }
            match e.kind {
                Kind::Dir if !recursive => println!("Skipped {}: a directory", self.display(&child)),
                Kind::Dir => {
                    let name = self.fs(child.part)?.pc_directory(&e.name);
                    self.get_dir(&child, &dest.join(name), yes, options, taken)?
                }
                Kind::File | Kind::HardLink { .. } => {
                    let Some(to) = self.fs(child.part)?.to_pc(&e, To::Directory(dest), options, taken)? else {
                        println!("Skipped {}: file already exists", self.display(&child));
                        continue;
                    };
                    match self.get_file(&child, &to, &e, yes) {
                        Err(m) if e.kind != Kind::File && m.ends_with(": is a directory") => {
                            println!("Skipped {}: a hard link to a directory", self.display(&child));
                        }
                        r => r?,
                    }
                }
                Kind::SoftLink => println!("Skipped {}: a soft link", self.display(&child)),
            }
        }
        Ok(())
    }

    /// Checks protection and prompts before `l` is replaced. False if the user
    /// declined.
    fn may_replace(&mut self, l: &Loc, e: &Entry, yes: bool, force: bool) -> Result<bool, String> {
        match e.kind {
            Kind::Dir | Kind::HardLink { dir: true } => return Err(format!("{}: is a directory", self.display(l))),
            Kind::File | Kind::SoftLink | Kind::HardLink { dir: false } => {}
        }
        if let Some(why) = e.protection(Change::Replace)
            && !force
        {
            return Err(self.about(l, &format!("is {why}. Use --force to replace it")));
        }
        let d = self.display(l);
        if self.ask(yes, &format!("Replace {d}?"))? {
            Ok(true)
        } else {
            println!("Skipped {d}");
            Ok(false)
        }
    }

    fn put(&mut self, a: &PutArgs) -> Result<(), String> {
        let meta = std::fs::metadata(&a.pc).map_err(|e| format!("{}: {}", a.pc.display(), text::os(&e)))?;
        let pc_name = a
            .pc
            .canonicalize()
            .ok()
            .and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
            .ok_or_else(|| format!("{}: doesn't have a name", a.pc.display()))?;
        let dest = self.resolve(a.path.as_deref().unwrap_or(""))?;
        let (mut dest, there) = self.destination(dest)?;
        let into = there.is_some_and(|e| e.kind == Kind::Dir);
        if meta.is_dir() {
            if !a.recursive {
                return Err(format!("{}: is a directory\nUse put -r to copy it", a.pc.display()));
            }
            // A disk whose directories `put` doesn't create gets the directory's contents.
            match self.rules(dest.part).directories {
                Directories::Any if into => dest = self.child(&dest, &pc_name),
                Directories::Any => {}
                directories if into || matches!(directories, Directories::None { on_pc: true, .. }) => {
                    self.check_directories(&a.pc, &dest, &directories)?
                }
                _ => {}
            }
            self.put_dir(&a.pc, &dest, a)
        } else {
            let new = self.incoming(&a.pc, &pc_name, dest.part, a)?;
            if into {
                dest = self.new_in(&dest, &new)?;
            }
            self.put_file(&a.pc, &dest, &new, a)
        }
    }

    /// The form on the disk of the PC file at `path`, called `name`.
    fn incoming(&mut self, path: &Path, name: &str, part: usize, a: &PutArgs) -> Result<Incoming, String> {
        let modified = std::fs::metadata(path).and_then(|m| m.modified());
        let date = modified.map_or_else(|_| DateStamp::now(), DateStamp::from_system_time);
        self.fs(part)?.incoming(path, name, date, &a.own)
    }

    /// The new file in the directory `dir`.
    fn new_in(&mut self, dir: &Loc, new: &Incoming) -> Result<Loc, String> {
        match &new.name {
            Name::Disk(name) => Ok(self.child(dir, name)),
            Name::Pc(name) => self.new_child(dir, name),
        }
    }

    fn put_file(&mut self, src: &Path, dest: &Loc, new: &Incoming, a: &PutArgs) -> Result<(), String> {
        let (yes, force) = (a.yes, a.force);
        let (dest, there) = self.destination(dest.clone())?;
        let dest = &dest;
        if let Some(e) = there
            && !self.may_replace(dest, &e, yes, force)?
        {
            return Ok(());
        }
        let failed = |e: io::Error| format!("{}: {}", src.display(), text::os(&e));
        let file = File::open(src).map_err(failed)?;
        let length = file.metadata().map_err(failed)?.len();
        let mut from = io::BufReader::new(file);
        let converted;
        let (from, size): (&mut dyn Read, u64) = match &new.contents {
            Contents::Memory(contents) => (&mut &contents[..], contents.len() as u64),
            Contents::File { skip, convert } => {
                from.seek_relative(*skip as i64).map_err(failed)?;
                match convert {
                    None => (&mut from, length - *skip as u64),
                    Some(convert) => {
                        let mut contents = Vec::new();
                        from.read_to_end(&mut contents).map_err(failed)?;
                        converted = convert(&contents);
                        (&mut &converted[..], converted.len() as u64)
                    }
                }
            }
        };
        let name = dest.path.last().map(|n| self.shown_name(dest.part, n)).unwrap_or_default();
        let mut progress = Progress::new(&name, size);
        let names = dest.names();
        let r = {
            let mut reader = Counted {
                inner: from,
                progress: &mut progress,
            };
            self.fs(dest.part)?.create(&names, size, &mut reader, &new.attributes)
        };
        progress.end();
        r.map_err(|e| match is::<SourceError>(&e) {
            true => format!("{}: {e}", src.display()),
            false => self.fail_new(dest, &e),
        })
    }

    /// The message for a failure to create `l`, or to move a file to it. When a
    /// directory in its path isn't there, it is about that.
    fn fail_new(&mut self, l: &Loc, e: &io::Error) -> String {
        if e.kind() == io::ErrorKind::NotFound {
            for n in 1..l.path.len() {
                let dir = l.above(l.path.len() - n);
                if matches!(self.stat(&dir), Ok(None)) {
                    return self.fail(&dir, e);
                }
            }
        }
        self.fail(l, e)
    }

    /// Checks that the disk has a directory in `dest` for each one in the
    /// PC directory `src`, when `put` doesn't create them.
    fn check_directories(&mut self, src: &Path, dest: &Loc, directories: &Directories) -> Result<(), String> {
        for (path, name) in pc_entries(src)? {
            if !path.is_dir() {
                continue;
            }
            let create = match directories {
                Directories::Any => return Ok(()),
                Directories::None { error, .. } => return Err(format!("{}: {error}", path.display())),
                Directories::Sized { create, .. } => create,
            };
            let child = self.new_child(dest, &name)?;
            self.check_directory(&child, create)?;
            self.check_directories(&path, &child, directories)?;
        }
        Ok(())
    }

    /// Checks that the disk has the directory `dest`. `create` is what to do otherwise.
    fn check_directory(&mut self, dest: &Loc, create: &str) -> Result<(), String> {
        match self.stat(dest)? {
            Some(e) if e.kind == Kind::Dir => Ok(()),
            Some(_) => Err(format!("{}: not a directory", self.display(dest))),
            None => Err(self.about(dest, &format!("not found\n{create}"))),
        }
    }

    fn put_dir(&mut self, src: &Path, dest: &Loc, a: &PutArgs) -> Result<(), String> {
        match self.stat(dest)? {
            Some(e) if e.kind == Kind::Dir => {}
            Some(_) => return Err(format!("{}: not a directory", self.display(dest))),
            None if let Directories::Sized { create, .. } = self.rules(dest.part).directories => {
                return self.check_directory(dest, create);
            }
            None => {
                let names = dest.names();
                let attributes = self.new_directory(dest.part, &Typed::none(Command::Put))?;
                let r = self.fs(dest.part)?.mkdir(&names, &attributes);
                r.map_err(|e| self.fail(dest, &e))?;
            }
        }
        for (path, name) in pc_entries(src)? {
            stop::check().map_err(|e| io_msg(&e))?;
            let meta = std::fs::metadata(&path).map_err(|e| format!("{}: {}", path.display(), text::os(&e)))?;
            if meta.is_dir() {
                let child = self.new_child(dest, &name)?;
                self.put_dir(&path, &child, a)?;
            } else if meta.is_file() {
                let new = self.incoming(&path, &name, dest.part, a)?;
                let child = self.new_in(dest, &new)?;
                self.put_file(&path, &child, &new, a)?;
            } else {
                println!("Skipped {}: not a file or directory", path.display());
            }
        }
        Ok(())
    }

    /// `cp` from the disk of another session to this one's.
    pub fn copy_from(&mut self, source: &mut Session, a: &CpArgs) -> Result<(), String> {
        self.inside.clear();
        source.inside.clear();
        if self.write_protected {
            return Err(format!("{}: write-protected", self.name()));
        }
        match self.cp(Some(source), a) {
            Err(_) if stop::requested() => Err("Copy aborted.".into()),
            r => r,
        }
    }

    /// Copies to this session's disk from `other`'s, or within this session's
    /// disk when `other` is None.
    fn cp(&mut self, mut other: Option<&mut Session>, a: &CpArgs) -> Result<(), String> {
        let source = source_of(self, &mut other);
        let found = match source.select(&a.from)? {
            Some(found) => found,
            None => {
                let src = source.resolve(&a.from)?;
                let e = source.exists(&src)?;
                vec![(src, e)]
            }
        };
        let dest = self.resolve(&a.to)?;
        if a.recursive
            && let Directories::None { error, .. } = self.rules(dest.part).directories
        {
            let source = source_of(self, &mut other);
            if let Some(dir) = source.first_directory(&found)? {
                return Err(source.about(&dir, &error));
            }
        }
        if let [(src, e)] = &found[..] {
            return self.cp_entry(&mut other, src, e, dest, a);
        }
        if self.stat(&dest)?.is_none_or(|d| d.kind != Kind::Dir) {
            return Err(self.about(&dest, "not a directory"));
        }
        for (src, e) in &found {
            stop::check().map_err(|err| io_msg(&err))?;
            let why = e.not_copied().map(|why| why.skipped);
            let why = why.or((e.kind == Kind::Dir && !a.recursive).then_some("a directory"));
            if let Some(why) = why {
                println!("Skipped {}: {why}", source_of(self, &mut other).display(src));
                continue;
            }
            self.cp_entry(&mut other, src, e, dest.clone(), a)?;
        }
        Ok(())
    }

    /// The first directory that a copy of `entries` creates. A volume's root is
    /// copied as its contents.
    fn first_directory(&mut self, entries: &[(Loc, Entry)]) -> Result<Option<Loc>, String> {
        for (l, _) in entries.iter().filter(|(_, e)| e.kind == Kind::Dir) {
            if !l.path.is_empty() {
                return Ok(Some(l.clone()));
            }
            let names = l.names();
            let r = self.fs(l.part)?.list(&names);
            let contents = r.map_err(|err| self.fail(l, &err))?;
            if let Some(dir) = contents.iter().find(|e| e.kind == Kind::Dir) {
                return Ok(Some(self.child(l, &dir.name)));
            }
        }
        Ok(None)
    }

    /// Copies one file or directory to `dest`, or into it when it is a directory.
    fn cp_entry(
        &mut self,
        other: &mut Option<&mut Session>,
        src: &Loc,
        e: &Entry,
        mut dest: Loc,
        a: &CpArgs,
    ) -> Result<(), String> {
        let (src, e) = source_of(self, other).source_entry(src.clone(), e.clone())?;
        let (src, e) = (&src, &e);
        // A volume's root is copied as its contents, and anything else into a
        // destination directory under its own name.
        let (to, there) = self.destination(dest)?;
        dest = to;
        if !src.path.is_empty() && there.is_some_and(|d| d.kind == Kind::Dir) {
            dest = self.copied_to(other, src, &dest, e)?;
        }
        let inside = other.is_none() && src.part == dest.part && self.starts_with(&dest, src);
        if let Some(why) = e.not_copied() {
            return Err(source_of(self, other).about(src, why.error));
        }
        let wrong = if e.kind == Kind::Dir && !a.recursive {
            Some("is a directory\nUse cp -r to copy it")
        } else if inside && src.path.len() == dest.path.len() {
            Some("source and destination are the same")
        } else if inside && e.kind == Kind::Dir {
            Some("can't be copied into itself")
        } else {
            None
        };
        if let Some(why) = wrong {
            return Err(source_of(self, other).about(src, why));
        }
        if e.kind == Kind::Dir {
            self.cp_dir(other, src, &dest, e, a)
        } else {
            self.cp_file(other, src, &dest, e, a)
        }
    }

    /// Whether the disk that `src` is on has another DOS than the one that `dest` is on.
    fn is_other_form(&mut self, other: &mut Option<&mut Session>, src: &Loc, dest: &Loc) -> bool {
        source_of(self, other).rules(src.part).form != self.rules(dest.part).form
    }

    /// The place in the directory `dest` of a copy of `e`, which `src` is or contains.
    fn copied_to(&mut self, other: &mut Option<&mut Session>, src: &Loc, dest: &Loc, e: &Entry) -> Result<Loc, String> {
        if !self.is_other_form(other, src, dest) {
            return Ok(self.child(dest, &e.name));
        }
        let name = source_of(self, other).shown_name(src.part, &e.name);
        self.new_child(dest, &name)
    }

    fn cp_file(
        &mut self,
        other: &mut Option<&mut Session>,
        src: &Loc,
        dest: &Loc,
        e: &Entry,
        a: &CpArgs,
    ) -> Result<(), String> {
        let (dest, there) = self.destination(dest.clone())?;
        let dest = &dest;
        if let Some(d) = there
            && !self.may_replace(dest, &d, a.yes, a.force)?
        {
            return Ok(());
        }
        let name = dest.path.last().map(|n| self.shown_name(dest.part, n)).unwrap_or_default();
        let mut progress = Progress::copy(&name, e.size);
        let mut data = Vec::new();
        let source = source_of(self, other);
        let names = src.names();
        let r = {
            let mut w = Counted {
                inner: &mut data,
                progress: &mut progress,
            };
            source.fs(src.part)?.read(&names, &mut w)
        };
        if let Err(err) = r {
            progress.end();
            return Err(source.fail(src, &err));
        }
        let mut attributes = e.attributes.clone();
        if self.is_other_form(other, src, dest) {
            (data, attributes) = self.fs(dest.part)?.adopt(data, &attributes);
        }
        let names = dest.names();
        let r = {
            let mut reader = Counted {
                inner: data.as_slice(),
                progress: &mut progress,
            };
            self.fs(dest.part)?.create(&names, data.len() as u64, &mut reader, &attributes)
        };
        progress.end();
        r.map_err(|err| self.fail_new(dest, &err))
    }

    fn cp_dir(
        &mut self,
        other: &mut Option<&mut Session>,
        src: &Loc,
        dest: &Loc,
        e: &Entry,
        a: &CpArgs,
    ) -> Result<(), String> {
        source_of(self, other).enter(src)?;
        let (dest, there) = self.destination(dest.clone())?;
        let dest = &dest;
        match there {
            Some(d) if d.kind == Kind::Dir => {}
            Some(_) => return Err(format!("{}: not a directory", self.display(dest))),
            // An entire disk isn't a size a directory can have, and one from a disk with another
            // DOS doesn't have a size.
            None if (src.path.is_empty() || self.is_other_form(other, src, dest))
                && let Directories::Sized { create, .. } = self.rules(dest.part).directories =>
            {
                self.check_directory(dest, create)?
            }
            None => {
                let names = dest.names();
                let mut attributes = e.attributes.clone();
                if self.is_other_form(other, src, dest) {
                    (_, attributes) = self.fs(dest.part)?.adopt(Vec::new(), &attributes);
                }
                let r = self.fs(dest.part)?.mkdir(&names, &attributes);
                r.map_err(|err| self.fail_new(dest, &err))?;
            }
        }
        let source = source_of(self, other);
        let names = src.names();
        let r = source.fs(src.part)?.list(&names);
        let mut entries = r.map_err(|err| source.fail(src, &err))?;
        source.sort(src.part, &mut entries);
        for e in entries {
            stop::check().map_err(|err| io_msg(&err))?;
            // Its name is displayed as the disk copied to displays names.
            let child = src.child(&e.name, &self.shown_name(dest.part, &e.name));
            let to = self.copied_to(other, src, dest, &e)?;
            if let Some(why) = e.not_copied() {
                let shown = source_of(self, other).display(&child);
                println!("Skipped {shown}: {}", why.skipped);
                continue;
            }
            match e.kind {
                Kind::Dir => self.cp_dir(other, &child, &to, &e, a)?,
                Kind::File => self.cp_file(other, &child, &to, &e, a)?,
                Kind::HardLink { .. } => match self.cp_file(other, &child, &to, &e, a) {
                    Err(m) if m.ends_with(": is a directory") => {
                        let shown = source_of(self, other).display(&child);
                        println!("Skipped {shown}: a hard link to a directory");
                    }
                    r => r?,
                },
                Kind::SoftLink => {
                    let shown = source_of(self, other).display(&child);
                    println!("Skipped {shown}: a soft link");
                }
            }
        }
        source_of(self, other).inside.pop();
        Ok(())
    }

    fn rm(&mut self, a: &RmArgs) -> Result<(), String> {
        self.deleting = true;
        let removed = self.removed(a);
        self.deleting = false;
        removed
    }

    fn removed(&mut self, a: &RmArgs) -> Result<(), String> {
        if let Some(found) = self.select(&a.path)? {
            return self.rm_selected(found, a);
        }
        let l = self.resolve(&a.path)?;
        let e = self.exists(&l)?;
        if let Some(why) = e.not_deleted() {
            return Err(self.about(&l, why.error));
        }
        if let Some(why) = e.protection(Change::Delete)
            && !a.force
        {
            return Err(self.about(&l, &format!("is {why}. Use --force to delete it")));
        }
        self.delete(&l)
    }

    fn delete(&mut self, l: &Loc) -> Result<(), String> {
        let names = l.names();
        let r = self.fs(l.part)?.delete(&names);
        r.map_err(|e| self.fail(l, &e))
    }

    /// Deletes the files a pattern selected, after a question that lists them.
    fn rm_selected(&mut self, found: Vec<(Loc, Entry)>, a: &RmArgs) -> Result<(), String> {
        let mut deleted = Vec::new();
        for (l, e) in found {
            let why = if let Some(why) = e.not_deleted() {
                Some(why.skipped)
            } else if let Some(why) = e.protection(Change::Delete)
                && !a.force
            {
                Some(why)
            } else if e.kind == Kind::Dir && !self.is_empty(&l)? {
                Some("directory not empty")
            } else {
                None
            };
            match why {
                Some(why) => println!("Skipped {}: {why}", self.display(&l)),
                None => deleted.push((l, e)),
            }
        }
        if deleted.is_empty() {
            return Ok(());
        }
        // Ctrl-C while the disk was read stops the command, not the question.
        stop::check().map_err(|e| io_msg(&e))?;
        if !a.yes && !self.yes {
            for (l, _) in &deleted {
                println!("{}", self.display(l));
            }
        }
        let count = |n: usize, one: &str, many: &str| (n > 0).then(|| format!("{n} {}", if n == 1 { one } else { many }));
        let dirs = deleted.iter().filter(|(_, e)| e.kind == Kind::Dir).count();
        let counts = [count(deleted.len() - dirs, "file", "files"), count(dirs, "directory", "directories")];
        let counts = counts.into_iter().flatten().collect::<Vec<_>>().join(" and ");
        if !self.ask(a.yes, &format!("Delete {counts}?"))? {
            println!("{}", text::CANCELLED);
            return Ok(());
        }
        let part = deleted[0].0.part;
        let paths: Vec<Vec<&str>> = deleted.iter().map(|(l, _)| l.names()).collect();
        let r = self.fs(part)?.patterns().expect("a pattern selected them").delete_all(&paths);
        r.map_err(|(path, e)| {
            let l = deleted.iter().find(|(l, _)| l.path == path).map_or(&deleted[0].0, |(l, _)| l);
            self.fail(l, &e)
        })
    }

    fn is_empty(&mut self, dir: &Loc) -> Result<bool, String> {
        let names = dir.names();
        let r = self.fs(dir.part)?.list(&names);
        r.map(|entries| entries.is_empty()).map_err(|e| self.fail(dir, &e))
    }

    fn mv(&mut self, a: &MvArgs) -> Result<(), String> {
        let from = self.resolve(&a.from)?;
        let e = self.exists(&from)?;
        let mut to = self.resolve(&a.to)?;
        if to.part != from.part {
            return Err("mv moves within a single volume".into());
        }
        if let Some(t) = self.stat(&to)?
            && t.kind == Kind::Dir
            && to.path != from.path
        {
            to = self.child(&to, &e.name);
        }
        if to.parent() != from.parent()
            && let Directories::Sized { mv, .. } = self.rules(from.part).directories
        {
            return Err(mv.into());
        }
        let same = to.path.len() == from.path.len() && self.starts_with(&to, &from);
        if !same
            && let Some(t) = self.stat(&to)?
            && !self.may_replace(&to, &t, a.yes, a.force)?
        {
            return Ok(());
        }
        let (f, t) = (from.names(), to.names());
        let r = self.fs(from.part)?.rename(&f, &t);
        // The source was found, so any other error about a name is about the
        // destination's.
        let into_itself = self.starts_with(&to, &from);
        r.map_err(|e| match e.kind() {
            io::ErrorKind::InvalidInput if into_itself => self.fail(&from, &e),
            io::ErrorKind::InvalidInput
            | io::ErrorKind::AlreadyExists
            | io::ErrorKind::NotFound => self.fail_new(&to, &e),
            _ => self.fail(&from, &e),
        })
    }
}

/// Displays `prompt` and waits for Enter. Ctrl-C and end of input stop the
/// command.
pub fn wait_for_enter(prompt: &str) -> Result<(), String> {
    let mut editor = DefaultEditor::new().map_err(|e| e.to_string())?;
    match editor.readline(&format!("{prompt} ")) {
        Ok(_) => Ok(()),
        Err(ReadlineError::Eof | ReadlineError::Interrupted) => Err(text::CANCELLED.into()),
        Err(e) => Err(e.to_string()),
    }
}

/// The session `cp` reads from.
fn source_of<'a>(dest: &'a mut Session, other: &'a mut Option<&mut Session>) -> &'a mut Session {
    match other {
        Some(source) => source,
        None => dest,
    }
}

/// Prompts for yes or no on the terminal. Ctrl-C stops the command.
pub fn ask(question: &str) -> Result<bool, String> {
    let mut editor = DefaultEditor::new().map_err(|e| e.to_string())?;
    match editor.readline(&format!("{question} [y/N] ")) {
        Ok(a) => Ok(matches!(a.trim().to_ascii_lowercase().as_str(), "y" | "yes")),
        Err(ReadlineError::Eof) => Ok(false),
        Err(ReadlineError::Interrupted) => Err(text::CANCELLED.into()),
        Err(e) => Err(e.to_string()),
    }
}

/// The names of the volumes on the disk's partitions, none when it has no
/// partition table or a volume doesn't open.
pub fn volume_names(disk: &Arc<Disk>) -> Vec<String> {
    let Ok(mut s) = Session::load_new(disk.clone()) else {
        return Vec::new();
    };
    (0..s.parts.len()).filter_map(|p| s.volume_name(p)).collect()
}

/// Whether an error is a `T`.
fn is<T: std::error::Error + 'static>(e: &io::Error) -> bool {
    e.get_ref().is_some_and(|e| e.is::<T>())
}

pub fn confirm() -> Result<bool, String> {
    ask("Continue?")
}

/// Displays a listing. The codes that reverse characters are left out when the
/// output isn't a terminal.
fn display(lines: &[String]) -> Result<(), String> {
    let mut out = anstream::stdout().lock();
    lines.iter().try_for_each(|line| writeln!(out, "{line}")).map_err(|e| text::os(&e))
}

/// The paths and names in the PC directory `dir`, sorted by name.
fn pc_entries(dir: &Path) -> Result<Vec<(PathBuf, String)>, String> {
    let mut entries: Vec<_> = std::fs::read_dir(dir)
        .and_then(|d| d.collect::<io::Result<Vec<_>>>())
        .map_err(|e| format!("{}: {}", dir.display(), text::os(&e)))?;
    entries.sort_by_key(|e| e.file_name());
    Ok(entries.into_iter().map(|e| (e.path(), e.file_name().to_string_lossy().into_owned())).collect())
}

/// Writes a file's contents, converted to PC text by `text`.
struct TextOut<T> {
    to: T,
    text: Option<ToPc>,
}

impl<T: Write> Write for TextOut<T> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self.text {
            Some(to_pc) => self.to.write_all(&to_pc(buf)).map(|_| buf.len()),
            None => self.to.write(buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        self.to.flush()
    }
}

pub fn size(bytes: u64) -> String {
    const K: f64 = 1024.0;
    let b = bytes as f64;
    if b >= K * K * K {
        format!("{:.2} GiB", b / (K * K * K))
    } else if b >= K * K {
        format!("{:.1} MiB", b / (K * K))
    } else if b >= K {
        format!("{:.1} KiB", b / K)
    } else {
        format!("{bytes} B")
    }
}

/// One line of bytes done, total and rate, redrawn while a file is copied.
/// Nothing is displayed when the output isn't a terminal.
pub struct Progress {
    name: String,
    total: u64,
    done: u64,
    start: Instant,
    drawn: Option<Instant>,
    width: usize,
    tty: bool,
    /// Times each byte is counted: 2 for a copy, which reads and writes it.
    passes: u64,
}

impl Progress {
    pub fn new(name: &str, total: u64) -> Self {
        Self {
            name: name.to_string(),
            total,
            done: 0,
            start: Instant::now(),
            drawn: None,
            width: 0,
            tty: io::stdout().is_terminal(),
            passes: 1,
        }
    }

    /// Progress of a file that is read and then written.
    pub fn copy(name: &str, total: u64) -> Self {
        Self {
            passes: 2,
            ..Self::new(name, total)
        }
    }

    pub fn add(&mut self, n: usize) {
        self.done += n as u64;
        if self.drawn.is_none_or(|t| t.elapsed() >= Duration::from_millis(250)) {
            self.draw();
        }
    }

    fn draw(&mut self) {
        if !self.tty {
            return;
        }
        let secs = self.start.elapsed().as_secs_f64().max(0.001);
        let done = self.done / self.passes;
        let line = format!(
            "{}: {} of {}, {}/s",
            self.name,
            size(done),
            size(self.total),
            size((done as f64 / secs) as u64)
        );
        let pad = self.width.saturating_sub(line.chars().count());
        print!("\r{line}{}", " ".repeat(pad));
        let _ = io::stdout().flush();
        self.width = line.chars().count();
        self.drawn = Some(Instant::now());
    }

    pub fn end(&mut self) {
        if self.tty {
            self.draw();
            println!();
        }
    }
}

/// A reader or writer that counts bytes into a progress line.
struct Counted<'a, T> {
    inner: T,
    progress: &'a mut Progress,
}

impl<T: Read> Read for Counted<'_, T> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.progress.add(n);
        Ok(n)
    }
}

impl<T: Write> Write for Counted<'_, T> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let n = self.inner.write(buf)?;
        self.progress.add(n);
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

#[cfg(all(test, unix))]
mod cbm_tests;

#[cfg(all(test, unix))]
mod list_tests;

#[cfg(test)]
mod damage_tests;

#[cfg(test)]
mod damaged_rm_tests;

#[cfg(test)]
mod stop_tests;

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::fs::ffs::{self, PROTECT_DELETE};
    use crate::fs::ffs::tests::{bytes, check, image, protect, unsynced};
    use clap::Parser;
    use std::collections::BTreeMap;

    #[derive(Parser)]
    #[command(no_binary_name = true)]
    pub(super) struct Line {
        #[command(subcommand)]
        pub command: FileCommand,
    }

    fn amiga(e: &Entry) -> &ffs::Attributes {
        match &e.attributes {
            Attributes::Amiga(a) => a,
            _ => panic!("not an Amiga file"),
        }
    }

    fn session(path: &PathBuf) -> Session {
        Session::open(Arc::new(Disk::new(unsynced(path)))).unwrap()
    }

    pub(super) fn run(s: &mut Session, line: &str) -> Result<(), String> {
        let words: Vec<&str> = line.split(' ').collect();
        s.run(&Line::try_parse_from(words).unwrap().command)
    }

    pub(super) fn pc_dir(name: &str) -> PathBuf {
        let d = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp").join(name);
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn paths(s: &mut Session, text: &str) -> Result<(usize, Vec<String>), String> {
        s.resolve(text).map(|l| (l.part, l.path))
    }

    #[test]
    fn amiga_paths() {
        let path = image("paths.hdf", 16, 3);
        let mut s = session(&path);
        let v = |p: &[&str]| Ok((0, p.iter().map(|x| x.to_string()).collect()));
        assert_eq!(paths(&mut s, "DH0:a/b"), v(&["a", "b"]));
        assert_eq!(paths(&mut s, "dh0:a/"), v(&["a"]));
        assert_eq!(paths(&mut s, "test:a//b"), v(&["b"]));
        assert!(paths(&mut s, "DH0:/").unwrap_err().contains("above the root"));
        assert!(paths(&mut s, "Nope:x").unwrap_err().contains("no such device or volume"));
        assert!(paths(&mut s, "a").unwrap_err().contains("device or volume name"));
        run(&mut s, "mkdir DH0:a").unwrap();
        run(&mut s, "mkdir DH0:a/b").unwrap();
        s.cd(Some("Test:A/B")).unwrap();
        assert_eq!(s.prompt(), "Test:A/B> ");
        assert_eq!(paths(&mut s, "c"), v(&["A", "B", "c"]));
        assert_eq!(paths(&mut s, "/"), v(&["A"]));
        assert_eq!(paths(&mut s, "//c"), v(&["c"]));
        assert_eq!(paths(&mut s, ":c"), v(&["c"]));
        assert!(s.cd(Some("nope")).unwrap_err().ends_with("not found"));
    }

    #[test]
    fn errors_show_the_path_as_typed() {
        let path = image("shown.hdf", 16, 3);
        let mut s = session(&path);
        assert_eq!(run(&mut s, "rm dh0:nope").unwrap_err(), "dh0:nope: not found");
        assert_eq!(run(&mut s, "rm dh0:").unwrap_err(), "dh0: cannot delete the root directory");
        assert_eq!(
            run(&mut s, "ls nope").unwrap_err(),
            "nope: path must start with a device or volume name, for example DH0:"
        );
        run(&mut s, "mkdir DH0:D").unwrap();
        run(&mut s, "mkdir DH0:D/E").unwrap();
        assert_eq!(run(&mut s, "rm test:d").unwrap_err(), "test:d: directory not empty");
        assert_eq!(run(&mut s, "get DH0:").unwrap_err(), "DH0: is a directory\nUse get -r to copy it");
        assert_eq!(
            run(&mut s, "ls :").unwrap_err(),
            ": path must start with a device or volume name, for example DH0:"
        );
        assert_eq!(run(&mut s, "cp DH0: DH0:x").unwrap_err(), "DH0: is a directory\nUse cp -r to copy it");
    }

        #[test]
    fn put_get_and_type() {
        let path = image("putget.hdf", 16, 1);
        let dir = pc_dir("putget");
        let src = dir.join("src.bin");
        std::fs::write(&src, bytes(40_000, 1)).unwrap();
        let mut s = session(&path);
        run(&mut s, &format!("put {} DH0:", src.display())).unwrap();
        run(&mut s, "mkdir DH0:D").unwrap();
        run(&mut s, &format!("put {} DH0:D/other.bin", src.display())).unwrap();
        assert_eq!(check(&path).len(), 2);
        let pc_mtime = std::fs::metadata(&src).unwrap().modified().unwrap();
        let l = s.resolve("DH0:D/other.bin").unwrap();
        assert_eq!(s.exists(&l).unwrap().attributes.date().unwrap(), DateStamp::from_system_time(pc_mtime));
        s.cd(Some("DH0:D")).unwrap();
        run(&mut s, &format!("put {}", src.display())).unwrap();
        let l = s.resolve("DH0:D/src.bin").unwrap();
        assert!(s.exists(&l).is_ok());
        run(&mut s, "ls DH0:").unwrap();
        run(&mut s, "info --free").unwrap();
        let text = dir.join("text");
        std::fs::write(&text, "type test\n").unwrap();
        run(&mut s, &format!("put {} DH0:", text.display())).unwrap();
        run(&mut s, "type DH0:text").unwrap();
        let out = dir.join("out");
        std::fs::create_dir(&out).unwrap();
        run(&mut s, &format!("get DH0:src.bin {}", out.display())).unwrap();
        assert_eq!(std::fs::read(out.join("src.bin")).unwrap(), bytes(40_000, 1));
        let l = s.resolve("DH0:src.bin").unwrap();
        let e = s.exists(&l).unwrap();
        let mtime = std::fs::metadata(out.join("src.bin")).unwrap().modified().unwrap();
        assert_eq!(mtime, amiga(&e).date.to_system_time().unwrap());
        run(&mut s, &format!("get --yes DH0:D/other.bin {}", out.join("src.bin").display())).unwrap();
        assert!(run(&mut s, "get DH0:D").unwrap_err().contains("get -r"));
        assert!(run(&mut s, &format!("put {} DH0:", dir.display())).unwrap_err().contains("put -r"));
    }

    #[test]
    fn copies_trees_both_ways() {
        let path = image("tree.hdf", 16, 2);
        let dir = pc_dir("tree");
        let src = dir.join("Tree");
        std::fs::create_dir_all(src.join("Sub/Deeper")).unwrap();
        std::fs::create_dir_all(src.join("Empty")).unwrap();
        let mut want = BTreeMap::new();
        for (i, f) in ["a.txt", "Sub/b.bin", "Sub/Deeper/c.bin"].iter().enumerate() {
            let data = bytes(i * 30_000 + 5, i as u32);
            std::fs::write(src.join(f), &data).unwrap();
            want.insert(format!("Tree/{f}"), data);
        }
        let mut s = session(&path);
        run(&mut s, &format!("put -r {} DH0:", src.display())).unwrap();
        assert_eq!(check(&path), want);
        let l = s.resolve("DH0:Tree/Empty").unwrap();
        assert_eq!(s.exists(&l).unwrap().kind, Kind::Dir);
        let back = dir.join("back");
        run(&mut s, &format!("get -r DH0:Tree {}", back.display())).unwrap();
        for (f, data) in &want {
            assert_eq!(&std::fs::read(back.join(&f[5..])).unwrap(), data);
        }
        assert!(back.join("Empty").is_dir());
        // A second put -r into the existing tree replaces each file.
        run(&mut s, &format!("put -r --yes {} DH0:", src.display())).unwrap();
        assert_eq!(check(&path), want);
    }

    #[test]
    fn protection_and_replacing() {
        let path = image("protect.hdf", 16, 3);
        let dir = pc_dir("protect");
        let f = dir.join("f");
        std::fs::write(&f, b"new").unwrap();
        let mut s = session(&path);
        run(&mut s, &format!("put {} DH0:f", f.display())).unwrap();
        run(&mut s, &format!("put --yes {} DH0:g", f.display())).unwrap();
        protect(&path, &["f"], PROTECT_DELETE);
        let mut s = session(&path);
        let put = format!("put --yes {} DH0:f", f.display());
        assert!(run(&mut s, &put).unwrap_err().contains("--force"));
        assert!(run(&mut s, "rm DH0:f").unwrap_err().contains("--force"));
        assert!(run(&mut s, "mv --yes DH0:g DH0:f").unwrap_err().contains("--force"));
        run(&mut s, &format!("{put} --force")).unwrap();
        run(&mut s, "rm --force DH0:f").unwrap();
        run(&mut s, "mv DH0:g DH0:h").unwrap();
        run(&mut s, "mkdir DH0:D").unwrap();
        run(&mut s, "mv DH0:h DH0:D").unwrap();
        run(&mut s, "mv DH0:d/H DH0:D/h").unwrap();
        assert_eq!(check(&path), BTreeMap::from([("D/h".to_string(), b"new".to_vec())]));
        assert!(run(&mut s, "rm DH0:D").unwrap_err().ends_with("directory not empty"));
        assert!(run(&mut s, "mkdir DH0:D").unwrap_err().ends_with("already exists"));
        run(&mut s, "rm DH0:D/h").unwrap();
        run(&mut s, "rm DH0:D").unwrap();
        assert!(check(&path).is_empty());
    }

    #[test]
    fn cp_copies_within_a_disk() {
        let path = image("cp-within.hdf", 16, 3);
        let dir = pc_dir("cp-within");
        let f = dir.join("f");
        std::fs::write(&f, bytes(30_000, 7)).unwrap();
        let mut s = session(&path);
        run(&mut s, "mkdir DH0:a").unwrap();
        run(&mut s, "mkdir DH0:a/b").unwrap();
        run(&mut s, &format!("put {} DH0:a/b/f", f.display())).unwrap();
        let names = ["a", "b", "f"];
        let noted = |protection, comment: &str| {
            let new = ffs::Attributes::new(DateStamp::now());
            Attributes::Amiga(ffs::Attributes { protection, comment: comment.into(), ..new })
        };
        let data = bytes(30_000, 7);
        s.fs(0).unwrap().create(&names, 30_000, &mut data.as_slice(), &noted(0x40 | PROTECT_DELETE, "a note")).unwrap();

        run(&mut s, "cp DH0:a/b/f DH0:g").unwrap();
        let from = s.resolve("DH0:a/b/f").unwrap();
        let to = s.resolve("DH0:g").unwrap();
        let (from, to) = (s.exists(&from).unwrap(), s.exists(&to).unwrap());
        assert_eq!(to.attributes, from.attributes);
        assert_eq!((amiga(&to).protection, amiga(&to).comment.as_str()), (0x40 | PROTECT_DELETE, "a note"));
        // The copy is protected from deletion, as its source is.
        assert!(run(&mut s, "cp --yes DH0:a/b/f DH0:g").unwrap_err().contains("--force"));
        run(&mut s, "cp --yes --force DH0:a/b/f DH0:g").unwrap();

        assert!(run(&mut s, "cp DH0:a DH0:c").unwrap_err().contains("cp -r"));
        run(&mut s, "cp -r DH0:a DH0:c").unwrap();
        assert_eq!(check(&path)["c/b/f"], data);
        // Into an existing directory, under its own name.
        run(&mut s, "cp -r DH0:a DH0:c").unwrap();
        assert_eq!(check(&path)["c/a/b/f"], data);

        assert_eq!(run(&mut s, "cp DH0:g DH0:G").unwrap_err(), "DH0:g: source and destination are the same");
        assert_eq!(run(&mut s, "cp DH0:g DH0:").unwrap_err(), "DH0:g: source and destination are the same");
        assert_eq!(run(&mut s, "cp -r DH0:a DH0:A/b").unwrap_err(), "DH0:a: can't be copied into itself");
        assert_eq!(run(&mut s, "cp -r DH0: DH0:d").unwrap_err(), "DH0: can't be copied into itself");
    }

    #[test]
    fn cp_copies_between_disks() {
        let from = image("cp-from.hdf", 16, 3);
        let to = image("cp-to.hdf", 16, 3);
        let dir = pc_dir("cp-between");
        let f = dir.join("f");
        std::fs::write(&f, bytes(50_000, 3)).unwrap();
        let mut a = session(&from);
        let mut b = session(&to);
        let mut d = ffs::Attributes::new(DateStamp::now());
        (d.protection, d.comment) = (0x40, "a directory".into());
        a.fs(0).unwrap().mkdir(&["d"], &Attributes::Amiga(d)).unwrap();
        run(&mut a, "mkdir DH0:d/empty").unwrap();
        run(&mut a, &format!("put {} DH0:d/f", f.display())).unwrap();
        run(&mut a, &format!("put {} DH0:top", f.display())).unwrap();

        let copy = |b: &mut Session, a: &mut Session, line: &str| {
            let words: Vec<&str> = line.split(' ').collect();
            match Line::try_parse_from(words).unwrap().command {
                FileCommand::Cp(args) => b.copy_from(a, &args),
                _ => unreachable!(),
            }
        };
        // A volume's root is copied as its contents.
        copy(&mut b, &mut a, "cp -r DH0: DH0:").unwrap();
        let data = bytes(50_000, 3);
        assert_eq!(check(&to), BTreeMap::from([("d/f".to_string(), data.clone()), ("top".to_string(), data.clone())]));
        let l = b.resolve("DH0:d").unwrap();
        let d = b.exists(&l).unwrap();
        assert_eq!((amiga(&d).protection, amiga(&d).comment.as_str()), (0x40, "a directory"));
        let l = b.resolve("DH0:d/empty").unwrap();
        assert_eq!(b.exists(&l).unwrap().kind, Kind::Dir);
        assert!(copy(&mut b, &mut a, "cp DH0:nope DH0:x").unwrap_err().ends_with("not found"));
        copy(&mut b, &mut a, "cp --yes DH0:top DH0:d/f").unwrap();
    }

    #[test]
    fn disk_without_rdb() {
        let dir = pc_dir("nordb");
        let img = dir.join("blank.hdf");
        std::fs::File::create(&img).unwrap().set_len(1 << 20).unwrap();
        let e = Session::open(Arc::new(Disk::new(unsynced(&img)))).err().unwrap();
        assert!(e.contains("no partition table") && e.contains("Use or-dm format to erase the disk and partition it."));
    }

    /// The advice to partition it would erase the disk.
    #[test]
    fn a_commodore_image_with_another_extension() {
        let dir = pc_dir("extension");
        for (size, extension) in [(819_200, "d81"), (349_696, "d71"), (196_608, "d64"), (176_640, "d67"), (1_066_496, "d82"), (7_520_256, "d90")] {
            let img = dir.join("disk.img");
            std::fs::File::create(&img).unwrap().set_len(size).unwrap();
            let e = Session::open(Arc::new(Disk::new(Box::new(crate::backend::FileBackend::open(&img).unwrap())))).err().unwrap();
            assert_eq!(e, format!("{}: the extension must be .{extension}", img.display()));
        }
    }

    #[test]
    fn unsupported_filesystem() {
        let path = image("pfs.hdf", 16, 3);
        let mut f = std::fs::OpenOptions::new().read(true).write(true).open(&path).unwrap();
        use std::io::{Seek, SeekFrom};
        let mut part = [0u8; 512];
        f.seek(SeekFrom::Start(512)).unwrap();
        f.read_exact(&mut part).unwrap();
        crate::longs::put(&mut part, 48, u32::from_be_bytes(*b"PFS\x03"));
        crate::longs::checksum(&mut part, 64, 2);
        f.seek(SeekFrom::Start(512)).unwrap();
        f.write_all(&part).unwrap();
        drop(f);
        let mut s = session(&path);
        run(&mut s, "info").unwrap();
        let e = run(&mut s, "ls DH0:").unwrap_err();
        assert_eq!(e, "DH0: PFS3 (PFS\\3) isn't supported");
    }
}

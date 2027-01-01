//! The forms files on a Commodore disk have on the PC.
//!
//! A PC file has the disk file's type in its extension. A PC64 or Convert file
//! has it inside, with the name on the disk.

use std::collections::HashSet;
use std::fs::File;
use std::io::Read;
use std::path::{Path, PathBuf};

use super::{Attributes, FileType, convert, names, pc64};
use crate::fs::pc::{Name, extension, lower};
use crate::fs::{self, Entry};
use crate::text;

/// The types that have an extension of their own on the PC, and
/// `--file-type`'s values.
#[derive(Clone, Copy, Debug, PartialEq, clap::ValueEnum)]
pub enum PlainType {
    Prg,
    Seq,
    Usr,
}

impl From<PlainType> for FileType {
    fn from(t: PlainType) -> Self {
        match t {
            PlainType::Prg => FileType::Prg,
            PlainType::Seq => FileType::Seq,
            PlainType::Usr => FileType::Usr,
        }
    }
}

/// A type as a directory displays it.
pub fn type_name(t: FileType) -> &'static str {
    match t {
        FileType::Del => "DEL",
        FileType::Seq => "SEQ",
        FileType::Prg => "PRG",
        FileType::Usr => "USR",
        FileType::Rel => "REL",
        FileType::Partition => "CBM",
    }
}

/// Whether the file's contents are the only thing in it, so they can be text.
fn plain(a: &Attributes) -> bool {
    a.geos.is_none() && matches!(a.file_type, FileType::Prg | FileType::Seq | FileType::Usr)
}

/// The kind of a file that can't be text, for its error.
fn kind(a: &Attributes) -> &'static str {
    match a.file_type {
        _ if a.geos.is_some() => "a GEOS file",
        FileType::Rel => "a REL file",
        FileType::Del => "a DEL file",
        FileType::Partition => "a partition",
        FileType::Prg | FileType::Seq | FileType::Usr => "this file",
    }
}

/// A PC file that a file is copied to.
#[derive(Debug, PartialEq)]
pub struct Outgoing {
    pub path: PathBuf,
    /// The bytes before the contents.
    pub header: Vec<u8>,
    /// Whether the contents are converted to PC text.
    pub text: bool,
}

#[derive(Clone, Copy, Default)]
pub struct GetOptions {
    pub pc64: bool,
    pub text: bool,
}

fn pc64_header(e: &Entry, a: &Attributes) -> Result<Vec<u8>, String> {
    let name = names::bytes(&e.name).map_err(|e| e.to_string())?;
    Ok(pc64::header(&name, a.record_length).to_vec())
}

/// The PC file for `e` in the directory `dir`. `taken` has the files this
/// command has already written, in lower case. A second file with a PC64 file's
/// name has another number in its extension.
pub fn pc_file(dir: &Path, e: &Entry, a: &Attributes, o: GetOptions, taken: &HashSet<PathBuf>) -> Result<Outgoing, String> {
    let name = names::pc(&e.name, a.geos.is_some());
    if a.geos.is_some() {
        return Ok(Outgoing { path: dir.join(format!("{name}.cvt")), header: Vec::new(), text: false });
    }
    let same = names::new(&name).is_ok_and(|n| n == e.name);
    if plain(a) && same && !o.pc64 {
        let extension = type_name(a.file_type).to_ascii_lowercase();
        return Ok(Outgoing { path: dir.join(format!("{name}.{extension}")), header: Vec::new(), text: o.text });
    }
    let header = pc64_header(e, a)?;
    for n in 0.. {
        let Some(extension) = pc64::extension(a.file_type, n) else { break };
        let path = dir.join(format!("{name}.{extension}"));
        // One that is there is replaced only if it is the same disk file's.
        let other = || {
            let mut own = Vec::new();
            let read = File::open(&path).and_then(|f| f.take(pc64::HEADER as u64).read_to_end(&mut own));
            read.is_err() || pc64::parse(&own).is_none_or(|(name, _)| name != e.name)
        };
        if !taken.contains(&lower(&path)) && (!path.exists() || !other()) {
            return Ok(Outgoing { path, header, text: o.text && plain(a) });
        }
    }
    let [first, last] = [0, 99].map(|n| pc64::extension(a.file_type, n).unwrap_or_default());
    let path = dir.join(name);
    let path = path.display();
    Err(format!("{path}.{first} to {path}.{last}: files already exist\nUse a different PC directory"))
}

/// The form of a PC file whose name the user chose, from its extension. An
/// error follows the disk file's name.
pub fn chosen_file(path: &Path, e: &Entry, a: &Attributes, o: GetOptions) -> Result<Outgoing, String> {
    let extension = extension(path);
    let file = |header, text| Ok(Outgoing { path: path.to_path_buf(), header, text });
    match (a.geos.is_some(), extension == "cvt") {
        (true, true) => return file(Vec::new(), false),
        (true, false) => return Err("the PC file's extension must be .cvt".into()),
        (false, true) => return Err("not a GEOS file".into()),
        (false, false) => {}
    }
    match pc64::file_type(&extension) {
        Some(t) if t == a.file_type => file(pc64_header(e, a)?, o.text),
        None if !o.pc64 => file(Vec::new(), o.text),
        Some(t) => Err(format!("not a {} file", type_name(t))),
        None => {
            let [first, last] = [0, 99].map(|n| pc64::extension(a.file_type, n).unwrap_or_default());
            Err(format!("--pc64 requires an extension from .{first} to .{last}"))
        }
    }
}

/// The error for `option` with a file it doesn't apply to.
fn wrong_type(option: &str, a: &Attributes) -> String {
    match a.file_type {
        FileType::Rel if a.geos.is_none() => format!("{option} requires a PRG, SEQ or USR file"),
        _ => format!("{option} can't be used with {}", kind(a)),
    }
}

/// Fails for `--to-ascii` with a file that can't be text. An error follows the
/// file's name.
pub fn check_text(a: &Attributes) -> Result<(), String> {
    if plain(a) { Ok(()) } else { Err(wrong_type("--to-ascii", a)) }
}

/// A PC file that is copied to a disk.
pub struct Incoming {
    pub name: Name,
    pub attributes: Attributes,
    /// Bytes before the contents.
    pub header: usize,
}

/// The form on a disk of the PC file at `path`, called `name`. `file_type` is
/// `--file-type`'s.
pub fn incoming(path: &Path, name: &str, file_type: Option<PlainType>, text: bool) -> Result<Incoming, String> {
    let shown = path.display();
    let extension = extension(Path::new(name));
    let start = |len: usize| {
        let mut b = Vec::new();
        let read = File::open(path).and_then(|f| f.take(len as u64).read_to_end(&mut b));
        read.map(|_| b).map_err(|e| format!("{shown}: {}", text::os(&e)))
    };
    let only_plain = |a: &Attributes| match () {
        () if plain(a) => Ok(()),
        () if text => Err(format!("{shown}: {}", wrong_type("--to-petscii", a))),
        () if file_type.is_some() => Err(format!("{shown}: {}", wrong_type("--file-type", a))),
        () => Ok(()),
    };
    if extension == "cvt" {
        let (name, attributes) = convert::file(&start(convert::BLOCK)?).ok_or_else(|| format!("{shown}: not a Convert file"))?;
        only_plain(&attributes)?;
        return Ok(Incoming { name: Name::Disk(name), attributes, header: 0 });
    }
    if let Some(t) = pc64::file_type(&extension) {
        let (name, record_length) = pc64::parse(&start(pc64::HEADER)?).ok_or_else(|| format!("{shown}: not a PC64 file"))?;
        let mut attributes = Attributes::new(t);
        if t == FileType::Rel {
            attributes.record_length = record_length;
        }
        only_plain(&attributes)?;
        if let Some(t) = file_type {
            attributes.file_type = t.into();
        }
        return Ok(Incoming { name: Name::Disk(name), attributes, header: pc64::HEADER });
    }
    if extension == "rel" {
        return Err(format!("{shown}: doesn't have a record length. Use a .r00 file"));
    }
    let own = match extension.as_str() {
        "prg" => Some(FileType::Prg),
        "seq" => Some(FileType::Seq),
        "usr" => Some(FileType::Usr),
        _ => None,
    };
    let name = if own.is_some() { &name[..name.len() - extension.len() - 1] } else { name };
    let t = file_type.map(FileType::from).or(own).unwrap_or(FileType::Prg);
    Ok(Incoming { name: Name::Pc(name.to_string()), attributes: Attributes::new(t), header: 0 })
}

/// Commodore text as PC text. In text a C64 displays with lower case letters,
/// the unshifted letters are the lower case ones. A character a PC doesn't have
/// is `?`.
pub fn to_pc(text: &[u8]) -> Vec<u8> {
    let s: String = text
        .iter()
        .map(|&b| match b {
            b'\r' => '\n',
            0x41..=0x5A => (b + 0x20) as char,
            0x61..=0x7A => (b - 0x20) as char,
            0xC1..=0xDA => (b - 0x80) as char,
            0x20..=0x5B | 0x5D => b as char,
            0x5C => '£',
            0x5E => '^',
            0x5F => '_',
            0xA0 => ' ',
            _ => '?',
        })
        .collect();
    s.into_bytes()
}

/// PC text as Commodore text. A character a C64 doesn't have is `?`.
pub fn from_pc(text: &[u8]) -> Vec<u8> {
    let s = String::from_utf8_lossy(text);
    s.replace("\r\n", "\n")
        .chars()
        .map(|c| match c {
            '\n' => b'\r',
            'a'..='z' => c as u8 - 0x20,
            'A'..='Z' => c as u8 + 0x80,
            '£' => 0x5C,
            '^' => 0x5E,
            '_' => 0x5F,
            '\t' => b' ',
            ' '..='[' | ']' => c as u8,
            _ => b'?',
        })
        .collect()
}

pub fn attributes(e: &Entry) -> &Attributes {
    match &e.attributes {
        fs::Attributes::Cbm(a) => a,
        _ => unreachable!("a file on a CBM DOS disk"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_both_ways() {
        let commodore = b"H\xC5LLO\r1+1=2 \x5C\x5E\x5F";
        assert_eq!(to_pc(commodore), "hEllo\n1+1=2 £^_".as_bytes());
        assert_eq!(from_pc(&to_pc(commodore)), commodore);
        assert_eq!(from_pc("a\r\nb\té\\".as_bytes()), b"A\rB ??");
        assert_eq!(to_pc(b"\x01\x93A"), b"??a");
    }
}

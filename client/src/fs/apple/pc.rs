//! The forms Apple II files have on the PC.
//!
//! A PC file has the type in its extension. Its name has the auxiliary type when that isn't
//! the usual one, for example `LOGO_0x2000.bin`. A file whose name a PC can't have is an
//! AppleSingle file, which has the name and the type inside.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use super::{APPLESOFT, Attributes, BINARY, DIRECTORY, Dos, SYSTEM, TEXT, dos33, prodos, type_name, type_named, usual_aux};
use crate::fs::options::Typed;
pub use crate::fs::pc::Name;
use crate::fs::pc::{Contents, Form, Incoming as New, PcFile, To, ToPc, extension, lower};
use crate::fs::{self, DateStamp, Entry, Kind};
use crate::text;

/// AppleSingle's extension, which CiderPress has too.
const SINGLE: &str = "as";

/// Before the hexadecimal digits of an auxiliary type or a type.
const HEX: &str = "0x";

fn attributes(e: &Entry) -> &Attributes {
    match &e.attributes {
        fs::Attributes::Apple(a) => a,
        _ => unreachable!("a file on an Apple II disk"),
    }
}

/// `Filesystem::to_pc`, for either DOS. `shown` is the file's name as it's displayed.
pub fn to_pc_file(e: &Entry, shown: &str, to: To, o: &Typed, taken: &mut HashSet<PathBuf>) -> Option<PcFile> {
    let a = attributes(e);
    let text = o.has("to_ascii");
    let (out, text) = match to {
        To::Directory(dir) => (pc_file(dir, e, a, shown), text && a.file_type == TEXT),
        To::Chosen(path) => (chosen_file(path), text),
    };
    let form = match out.single {
        true => {
            let (name, a) = (e.name.clone(), a.clone());
            Form::Whole(Box::new(move |contents| single(&name, &a, contents)))
        }
        false => Form::After(Vec::new(), text.then_some(to_pc)),
    };
    taken.insert(lower(&out.path)).then_some(PcFile { path: out.path, form })
}

/// `Filesystem::text`, for either DOS.
pub fn text(e: &Entry, o: &Typed) -> Result<Option<ToPc>, String> {
    match o.has("to_ascii") {
        false => Ok(None),
        true if e.kind == Kind::File && attributes(e).file_type != TEXT => Err("--to-ascii requires a text file".into()),
        true => Ok(Some(to_pc)),
    }
}

/// `Filesystem::incoming`, for a disk with `dos`.
pub fn from_pc_file(dos: Dos, path: &Path, name: &str, date: DateStamp, o: &Typed) -> Result<New, String> {
    let new = incoming(path, name, o.value("address").copied(), o.has("to_apple").then_some(dos))?;
    let name = match new.name {
        Name::Disk(name) if dos.is_dos3() => Name::Disk(dos33::from_other(&name)),
        Name::Disk(name) => Name::Pc(dos33::display(&name)),
        name => name,
    };
    let attributes = Attributes { locked: new.locked, ..Attributes::new(new.file_type, new.aux, date) };
    Ok(New { name, attributes: fs::Attributes::Apple(attributes), contents: Contents::Memory(new.contents) })
}

/// `Filesystem::adopt`, for a disk with `dos`. A copy of a file from a disk without dates has
/// today's.
pub fn adopt(dos: Dos, mut contents: Vec<u8>, attributes: &fs::Attributes) -> (Vec<u8>, fs::Attributes) {
    let now = DateStamp::now();
    let mut a = match attributes {
        fs::Attributes::Apple(a) => a.clone(),
        other => Attributes::new(BINARY, 0, other.date().unwrap_or(now)),
    };
    if a.file_type == TEXT {
        contents.iter_mut().for_each(|b| *b = top_bit(*b, dos));
    }
    if a.file_type != DIRECTORY && a.modified.is_none() {
        (a.created, a.modified) = (Some(now), Some(now));
    }
    (contents, fs::Attributes::Apple(a))
}

/// A PC file that a file is copied to.
#[derive(Debug, PartialEq)]
pub struct Outgoing {
    pub path: PathBuf,
    /// Whether it's an AppleSingle file.
    pub single: bool,
}

/// Names Windows has for devices, with any extension.
fn is_reserved(name: &str) -> bool {
    let stem = name.split('.').next().unwrap_or_default().to_ascii_lowercase();
    let numbered = |start: &str| stem.strip_prefix(start).is_some_and(|n| n.len() == 1 && n.as_bytes()[0].is_ascii_digit());
    matches!(stem.as_str(), "con" | "prn" | "aux" | "nul") || numbered("com") || numbered("lpt")
}

/// The auxiliary type at the end of a name, for example 0x2000 in `LOGO_0x2000`, and the
/// name before it.
fn split_aux(name: &str) -> Option<(&str, u16)> {
    let (start, digits) = name.split_at_checked(name.len().checked_sub(4)?)?;
    let name = start.strip_suffix("_0x").or_else(|| start.strip_suffix("_0X"))?;
    let hex = digits.bytes().all(|b| b.is_ascii_hexdigit());
    hex.then(|| u16::from_str_radix(digits, 16).ok()).flatten().map(|aux| (name, aux))
}

fn extension_of(file_type: u8) -> String {
    match type_name(file_type) {
        t if t.starts_with('$') => format!("{HEX}{file_type:02x}"),
        t => t.to_ascii_lowercase(),
    }
}

/// The name of the PC file for a file. None when a PC file can't have it, or it wouldn't
/// be the same when it was copied back.
fn pc_name(name: &str, a: &Attributes) -> Option<String> {
    let allowed = |c: char| (' '..='~').contains(&c) && !"/\\:*?\"<>|".contains(c) && !c.is_ascii_lowercase();
    if name.is_empty() || name.trim() != name || !name.chars().all(allowed) || is_reserved(name) {
        return None;
    }
    let aux = if a.file_type == SYSTEM && a.aux == 0 { usual_aux(SYSTEM) } else { a.aux };
    let shown = if a.file_type == BINARY || aux != usual_aux(a.file_type) || split_aux(name).is_some() {
        format!("_{HEX}{aux:04X}")
    } else {
        String::new()
    };
    Some(format!("{name}{shown}.{}", extension_of(a.file_type)))
}

/// The PC file for `e` in the directory `dir`. `shown` is its name as it's displayed.
pub fn pc_file(dir: &Path, e: &Entry, a: &Attributes, shown: &str) -> Outgoing {
    // Its name on the disk can have characters that aren't displayed, or in inverse.
    let same = [dos33::new_name(shown), prodos::new_name(shown)].into_iter().any(|n| n.is_ok_and(|n| n == e.name));
    match pc_name(shown, a).filter(|_| same) {
        Some(name) => Outgoing { path: dir.join(name), single: false },
        None => {
            let safe: String = shown.chars().map(|c| if "/\\:*?\"<>|".contains(c) || c < ' ' { '_' } else { c }).collect();
            let safe = if is_reserved(&safe) { format!("_{safe}") } else { safe };
            Outgoing { path: dir.join(format!("{safe}.{SINGLE}")), single: true }
        }
    }
}

/// The form of a PC file whose name the user chose.
pub fn chosen_file(path: &Path) -> Outgoing {
    Outgoing { path: path.to_path_buf(), single: extension(path) == SINGLE }
}

/// A PC file that is copied to a disk.
pub struct Incoming {
    pub name: Name,
    pub file_type: u8,
    pub aux: u16,
    pub locked: bool,
    pub contents: Vec<u8>,
}

/// The form on a disk of the PC file at `path`, called `name`. `address` is `--address`'s,
/// and `to_apple` is set for text the disk's own programs read, which has the top bits set
/// on a DOS 3.3 disk.
pub fn incoming(path: &Path, name: &str, address: Option<u16>, to_apple: Option<Dos>) -> Result<Incoming, String> {
    let shown = path.display();
    let contents = std::fs::read(path).map_err(|e| format!("{shown}: {}", text::os(&e)))?;
    let new = from_pc(name, address, contents).map_err(|why| format!("{shown}: {why}"))?;
    if address.is_some() && new.file_type != BINARY {
        return Err(format!("{shown}: --address requires a binary program"));
    }
    match to_apple {
        None => Ok(new),
        Some(_) if new.file_type != TEXT => Err(format!("{shown}: --to-apple requires a text file")),
        Some(dos) => Ok(Incoming { contents: to_disk(&new.contents, dos), ..new }),
    }
}

fn from_pc(name: &str, address: Option<u16>, contents: Vec<u8>) -> Result<Incoming, String> {
    let (stem, extension) = name.rsplit_once('.').unwrap_or((name, ""));
    if extension.eq_ignore_ascii_case(SINGLE) {
        return parse_single(&contents).ok_or_else(|| "not an AppleSingle file".into());
    }
    let digits = extension.strip_prefix(HEX).or_else(|| extension.strip_prefix("0X")).filter(|d| d.len() == 2);
    let own = type_named(extension).or_else(|| digits.and_then(|d| u8::from_str_radix(d, 16).ok()));
    // One without a type of its own is a binary program with the extension in its name.
    let (stem, file_type) = own.map_or((name, BINARY), |t| (stem, t));
    let (stem, aux) = split_aux(stem).map_or((stem, None), |(stem, aux)| (stem, Some(aux)));
    let aux = match address.filter(|_| file_type == BINARY).or(aux) {
        Some(aux) => aux,
        None if file_type == BINARY => return Err("doesn't have an address. Use --address".into()),
        None => usual_aux(file_type),
    };
    if file_type == APPLESOFT && is_text(&contents) {
        return Err("not an Applesoft program".into());
    }
    Ok(Incoming { name: Name::Pc(stem.to_string()), file_type, aux, locked: false, contents })
}

/// Whether a file is a listing of a program, which other tools have in a `.bas`. A program
/// as Applesoft stores it has a 0 after each line.
fn is_text(b: &[u8]) -> bool {
    !b.is_empty() && b.iter().all(|b| matches!(b, b'\t' | b'\r' | b'\n' | b' '..=b'~'))
}

const MAGIC: u32 = 0x0005_1600;
const VERSION: u32 = 0x0002_0000;
/// An AppleSingle file's entries: its contents, name and ProDOS attributes.
const DATA: u32 = 1;
const NAME: u32 = 3;
const PRODOS: u32 = 11;
/// The bytes before the entries, and of each.
const HEADER: usize = 26;
const ENTRY: usize = 12;

/// ProDOS's access for a file that can be changed, and for a locked one.
const UNLOCKED: u16 = 0xE3;
const LOCKED: u16 = 0x21;
const WRITE: u16 = 0x02;

/// An AppleSingle file. The name has a byte for each character, as it is on the disk.
pub fn single(name: &str, a: &Attributes, contents: &[u8]) -> Vec<u8> {
    let name: Vec<u8> = name.chars().map(|c| c as u32 as u8).collect();
    let access = if a.locked { LOCKED } else { UNLOCKED };
    let prodos = [&access.to_be_bytes()[..], &(a.file_type as u16).to_be_bytes(), &(a.aux as u32).to_be_bytes()].concat();
    let parts = [(NAME, &name[..]), (PRODOS, &prodos), (DATA, contents)];
    let mut b = [MAGIC.to_be_bytes(), VERSION.to_be_bytes()].concat();
    b.resize(HEADER - 2, 0);
    b.extend((parts.len() as u16).to_be_bytes());
    let mut at = HEADER + parts.len() * ENTRY;
    for (id, part) in parts {
        b.extend([id, at as u32, part.len() as u32].map(u32::to_be_bytes).concat());
        at += part.len();
    }
    parts.iter().for_each(|(_, part)| b.extend(*part));
    b
}

fn parse_single(b: &[u8]) -> Option<Incoming> {
    let long = |at: usize| b.get(at..at + 4).map(|b| u32::from_be_bytes(b.try_into().expect("4 bytes")));
    if long(0)? != MAGIC || long(4)? != VERSION {
        return None;
    }
    let count = u16::from_be_bytes(b.get(HEADER - 2..HEADER)?.try_into().ok()?) as usize;
    let part = |id: u32| {
        (0..count).map(|n| HEADER + n * ENTRY).find(|&at| long(at) == Some(id)).and_then(|at| {
            let (from, len) = (long(at + 4)? as usize, long(at + 8)? as usize);
            b.get(from..from.checked_add(len)?)
        })
    };
    let prodos = part(PRODOS).filter(|p| p.len() >= 8)?;
    let word = |at: usize| u16::from_be_bytes([prodos[at], prodos[at + 1]]);
    Some(Incoming {
        name: Name::Disk(part(NAME)?.iter().map(|&b| b as char).collect()),
        file_type: word(2) as u8,
        aux: word(6),
        locked: word(0) & WRITE == 0,
        contents: part(DATA).unwrap_or_default().to_vec(),
    })
}

/// Apple II text as PC text. The top bits are set in a DOS 3.3 file. A 0, which ends the
/// text or fills a record, is left out.
pub fn to_pc(text: &[u8]) -> Vec<u8> {
    let c = |b: &u8| match b & 0x7F {
        0 => None,
        b'\r' => Some(b'\n'),
        c @ (b'\t' | b' '..=b'~') => Some(c),
        _ => Some(b'?'),
    };
    text.iter().filter_map(c).collect()
}

/// PC text as the text a disk's own programs read. A character an Apple II doesn't have is
/// `?`.
pub fn to_disk(text: &[u8], dos: Dos) -> Vec<u8> {
    let s = String::from_utf8_lossy(text);
    let c = |c: char| match c {
        '\n' => b'\r',
        '\t' | ' '..='~' => c as u8,
        _ => b'?',
    };
    s.replace("\r\n", "\n").chars().map(c).map(|b| top_bit(b, dos)).collect()
}

/// A character of a text file as `dos` has it. A 0 stays, as the end of the text.
pub fn top_bit(b: u8, dos: Dos) -> u8 {
    match dos {
        _ if b == 0 => 0,
        _ if dos.is_dos3() => b | 0x80,
        _ => b & 0x7F,
    }
}

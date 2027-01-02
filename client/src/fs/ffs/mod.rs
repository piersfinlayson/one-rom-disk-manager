//! The Amiga's Old and Fast File Systems, DOS\0 to DOS\3.
//!
//! The layout is the one in the Amiga NDK's `dos/filehandler.h` and the ADF
//! FAQ. Offsets marked from the end are counted back from the block's last
//! long, so they are right for any block size.
//!
//! A change writes, in order: the new blocks, the bitmap marking them used, then
//! the one block that links the header into its directory's hash chain. The new
//! blocks are a file's header, extension blocks and data, those on the same track
//! together. Blocks are freed only after they are unlinked.
//! The root's bitmap flag is clear while a change is under way so AmigaDOS
//! validates a volume left part way through a change.

mod dos;
pub mod empty;
pub mod hard_disk;
pub mod list;
pub mod rdb;
#[cfg(test)]
pub(crate) mod tests;
pub mod types;
pub mod volume;

pub use dos::DOS;
pub use dos::{FFS_INTL, partitions};
#[cfg(all(test, unix))]
pub use dos::OFS;

use std::collections::{BTreeSet, HashMap, HashSet};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use chrono::NaiveDate;

use crate::fs::options::Typed;
use crate::fs::pc::{Incoming, PcFile, To, ToPc};
use crate::fs::{
    self, Change, Damaged, DateStamp, Device, Directories, Entry, FileAttributes, Filesystem, Kind, NewBlocks, Only, PathError, Patterns,
    Rules, Unit, Unusable, Volume, WithoutPath, WrongPath,
};
use crate::longs::{checksum, get, put, sum};
use crate::stop;

const T_HEADER: u32 = 2;
const T_DATA: u32 = 8;
const T_LIST: u32 = 16;
const ST_ROOT: i32 = 1;
const ST_USERDIR: i32 = 2;
pub(crate) const ST_SOFTLINK: i32 = 3;
const ST_LINKDIR: i32 = 4;
const ST_FILE: i32 = -3;
pub(crate) const ST_LINKFILE: i32 = -4;

const MAX_NAME: usize = 30;
/// The most soft links that are followed one after another.
const MAX_SOFT: usize = 16;
const MAX_COMMENT: usize = 79;
const OFS_HEADER: usize = 24;

/// An AmigaDOS file's or directory's protection bits, date and comment.
#[derive(Clone, Debug, PartialEq)]
pub struct Attributes {
    /// A set `rwed` bit forbids the action.
    pub protection: u32,
    pub date: DateStamp,
    pub comment: String,
    /// A hard link's own protection, which deleting it depends on. `protection` is its
    /// target's.
    pub own: u32,
}

pub const PROTECT_DELETE: u32 = 1 << 0;
pub const PROTECT_WRITE: u32 = 1 << 2;

impl Attributes {
    /// Those of a new file.
    pub fn new(date: DateStamp) -> Self {
        Self { protection: 0, own: 0, date, comment: String::new() }
    }

    /// Those for a copy of a file with `attributes`. A file from another
    /// system gets a new file's.
    fn of(attributes: &fs::Attributes) -> Self {
        match attributes {
            fs::Attributes::Amiga(a) => a.clone(),
            _ => Self::new(attributes.date().unwrap_or_else(DateStamp::now)),
        }
    }
}

impl FileAttributes for Attributes {
    fn date(&self) -> Option<DateStamp> {
        Some(self.date)
    }

    fn protection(&self, change: Change) -> Option<&'static str> {
        match change {
            Change::Replace if self.protection & (PROTECT_DELETE | PROTECT_WRITE) != 0 => Some("protected from deletion or writing"),
            Change::Delete if self.own & PROTECT_DELETE != 0 => Some("protected from deletion"),
            _ => None,
        }
    }

    fn not_copied(&self) -> Option<Unusable> {
        None
    }

    fn not_deleted(&self) -> Option<Unusable> {
        None
    }
}

/// Longs from the end of a block.
const BM_FLAG: usize = 50;
const BM_PAGES: usize = 49;
const BM_EXT: usize = 24;
const PROTECT: usize = 48;
const BYTE_SIZE: usize = 47;
const COMMENT: usize = 46;
const DATE: usize = 23;
const NAME: usize = 20;
const DISK_DATE: usize = 10;
const REAL_ENTRY: usize = 11;
const NEXT_LINK: usize = 10;
const HASH_CHAIN: usize = 4;
const PARENT: usize = 3;
const EXTENSION: usize = 2;
const SEC_TYPE: usize = 1;

/// Longs in the root's bitmap block table.
const ROOT_BITMAPS: usize = 25;

/// Most blocks read or written in one call.
const RUN: usize = 128;

fn err(kind: io::ErrorKind, msg: impl Into<String>) -> io::Error {
    io::Error::new(kind, msg.into())
}

/// Converts a name to the Amiga's Latin-1, failing for a name AmigaDOS
/// can't store.
pub fn amiga_name(name: &str, max: usize) -> io::Result<Vec<u8>> {
    let invalid = |why: String| err(io::ErrorKind::InvalidInput, why);
    let b: Vec<u8> = name
        .chars()
        .map(|c| u8::try_from(c as u32).ok())
        .collect::<Option<_>>()
        .ok_or_else(|| invalid("names are Latin-1 characters".into()))?;
    if b.is_empty() {
        return Err(err(io::ErrorKind::InvalidInput, "a name can't be empty"));
    }
    if b.len() > max {
        return Err(invalid(format!("names can be a maximum of {max} characters")));
    }
    if !b.iter().all(|&c| (0x20..0x7F).contains(&c) || c >= 0xA0) {
        return Err(invalid("names are printable characters".into()));
    }
    if b.contains(&b':') || b.contains(&b'/') {
        return Err(invalid("names can't contain : or /".into()));
    }
    Ok(b)
}

/// The error for a soft link that can't be followed.
fn broken(target: &str) -> io::Error {
    err(io::ErrorKind::Unsupported, format!("is a soft link to {target}"))
}

fn latin1(b: &[u8]) -> String {
    b.iter().map(|&c| c as char).collect()
}

pub fn open(dev: Device) -> io::Result<Box<dyn Filesystem>> {
    Ok(Box::new(Ffs::open(dev)?))
}

struct Bitmap {
    blocks: Vec<u32>,
    data: HashMap<usize, Vec<u8>>,
    dirty: BTreeSet<usize>,
}

/// Where a hash chain points: a slot in a directory's hash table or an
/// entry's next-in-chain long.
#[derive(Clone, Copy)]
enum Link {
    Slot(u32, usize),
    Next(u32),
}

pub struct Ffs {
    dev: Device,
    longs: usize,
    hash_size: usize,
    ofs: bool,
    intl: bool,
    blocks: u32,
    root: u32,
    writable: bool,
    bitmap: Option<Bitmap>,
    device: String,
    /// Set by `end_loops`.
    ending: bool,
}

impl Ffs {
    pub fn open(dev: Device) -> io::Result<Self> {
        let bs = dev.block_size();
        if dev.blocks() > u32::MAX as u64 || dev.blocks() < dev.reserved as u64 + 2 {
            return Err(err(io::ErrorKind::Unsupported, "the partition's size isn't supported"));
        }
        let boot = dev.read(0, 1)?;
        let flags = match &boot[..4] {
            [b'D', b'O', b'S', f @ 0..=3] => *f,
            [b'D', b'O', b'S', _] => {
                return Err(err(
                    io::ErrorKind::Unsupported,
                    format!("{} isn't supported", types::describe(get(&boot, 0))),
                ));
            }
            _ => return Err(err(io::ErrorKind::InvalidData, "the partition hasn't been formatted")),
        };
        let blocks = dev.blocks() as u32;
        let mut fs = Self {
            longs: bs / 4,
            hash_size: bs / 4 - 56,
            ofs: flags & 1 == 0,
            intl: flags & 2 != 0,
            blocks,
            root: (dev.reserved + blocks - 1) / 2,
            writable: false,
            bitmap: None,
            device: dev.name.clone(),
            dev,
            ending: false,
        };
        let root = fs.header(fs.root).map_err(Damaged::in_directory(&[]))?;
        if fs.sec_type(&root) != ST_ROOT {
            return Err(err(io::ErrorKind::InvalidData, "the root block is damaged"));
        }
        fs.writable = fs.back(&root, BM_FLAG) == u32::MAX;
        Ok(fs)
    }

    fn at(&self, back: usize) -> usize {
        self.longs - back
    }

    fn back(&self, b: &[u8], back: usize) -> u32 {
        get(b, self.longs - back)
    }

    fn set_back(&self, b: &mut [u8], back: usize, v: u32) {
        put(b, self.longs - back, v)
    }

    fn sec_type(&self, b: &[u8]) -> i32 {
        self.back(b, SEC_TYPE) as i32
    }

    fn read_block(&self, n: u32) -> io::Result<Vec<u8>> {
        self.dev.read(n, 1)
    }

    /// Reads a header or extension block and checks its type and checksum.
    fn header(&self, n: u32) -> io::Result<Vec<u8>> {
        let b = self.read_block(n)?;
        let t = get(&b, 0);
        let own = n == self.root || get(&b, 1) == n;
        if (t != T_HEADER && t != T_LIST) || !own || sum(&b, self.longs) != 0 {
            return Err(Damaged::file(Some(format!("block {n}"))));
        }
        Ok(b)
    }

    fn write_header(&self, n: u32, b: &mut [u8]) -> io::Result<()> {
        checksum(b, self.longs, 5);
        self.dev.write(n, b)
    }

    /// The same for a new header or extension block, with a file's other new blocks.
    fn hold_header(&self, new: &mut NewBlocks, n: u32, mut b: Vec<u8>) {
        checksum(&mut b, self.longs, 5);
        new.hold(n, b);
    }

    fn name(&self, b: &[u8]) -> Vec<u8> {
        let at = self.at(NAME) * 4;
        let len = (b[at] as usize).min(MAX_NAME);
        b[at + 1..at + 1 + len].to_vec()
    }

    fn set_name(&self, b: &mut [u8], name: &[u8]) {
        let at = self.at(NAME) * 4;
        b[at..at + 1 + MAX_NAME].fill(0);
        b[at] = name.len() as u8;
        b[at + 1..at + 1 + name.len()].copy_from_slice(name);
    }

    fn set_date(&self, b: &mut [u8], back: usize, d: DateStamp) {
        self.set_back(b, back, d.days);
        self.set_back(b, back - 1, d.minutes);
        self.set_back(b, back - 2, d.ticks);
    }

    fn date(&self, b: &[u8]) -> DateStamp {
        DateStamp {
            days: self.back(b, DATE),
            minutes: self.back(b, DATE - 1),
            ticks: self.back(b, DATE - 2),
        }
    }

    fn upper(&self, c: u8) -> u8 {
        match c {
            b'a'..=b'z' => c - 32,
            0xE0..=0xFE if self.intl && c != 0xF7 => c - 32,
            _ => c,
        }
    }

    fn hash(&self, name: &[u8]) -> usize {
        let h = name
            .iter()
            .fold(name.len() as u32, |h, &c| (h * 13 + self.upper(c) as u32) & 0x7FF);
        h as usize % self.hash_size
    }

    fn same(&self, a: &[u8], b: &[u8]) -> bool {
        a.len() == b.len() && a.iter().zip(b).all(|(&x, &y)| self.upper(x) == self.upper(y))
    }

    fn slot_long(&self, slot: usize) -> usize {
        6 + slot
    }

    /// The directory block a directory entry stands for, following a hard
    /// link.
    fn dir_block(&self, n: u32) -> io::Result<u32> {
        let b = self.header(n)?;
        match self.sec_type(&b) {
            ST_ROOT | ST_USERDIR => Ok(n),
            ST_LINKDIR => Ok(self.back(&b, REAL_ENTRY)),
            _ => Err(err(io::ErrorKind::NotADirectory, "not a directory")),
        }
    }

    /// `dirs` is the path of `dir`.
    fn lookup(&self, dir: u32, name: &[u8], dirs: &[&str]) -> io::Result<Option<u32>> {
        if self.ending {
            self.end_loop(dir, self.hash(name)).map_err(Damaged::in_directory(dirs))?;
        }
        let d = self.header(dir).map_err(Damaged::in_directory(dirs))?;
        let mut n = get(&d, self.slot_long(self.hash(name)));
        let mut steps = 0;
        while n != 0 {
            // A damaged block with the name is the file's. Any other is the directory's.
            let b = self.header(n).map_err(|e| match self.read_block(n) {
                Ok(b) if self.same(&self.name(&b), name) => e,
                _ => Damaged::in_directory(dirs)(e),
            })?;
            if self.same(&self.name(&b), name) {
                return Ok(Some(n));
            }
            n = self.back(&b, HASH_CHAIN);
            steps += 1;
            if steps > self.blocks {
                return Err(Damaged::in_directory(dirs)(Damaged::file(Some(format!("block {dir}")))));
            }
        }
        Ok(None)
    }

    /// Ends a hash chain that loops where it comes round, before an entry leaves it or for `rm`.
    /// One that can't be read is left for the reader to report.
    fn end_loop(&self, dir: u32, slot: usize) -> io::Result<()> {
        if !self.writable {
            return Ok(());
        }
        let mut n = get(&self.header(dir)?, self.slot_long(slot));
        let mut seen = HashSet::new();
        while n != 0 {
            stop::check()?;
            let Ok(mut b) = self.header(n) else { return Ok(()) };
            seen.insert(n);
            n = self.back(&b, HASH_CHAIN);
            if seen.contains(&n) {
                let last = get(&b, 1);
                self.set_back(&mut b, HASH_CHAIN, 0);
                return self.write_header(last, &mut b);
            }
        }
        Ok(())
    }

    fn resolve_dir(&self, path: &[&str]) -> io::Result<u32> {
        Ok(self.resolve_links(path, 0)?.0)
    }

    /// The directory block of `path`, following soft links, and the path it was found at.
    fn resolve_links(&self, path: &[&str], hops: usize) -> io::Result<(u32, Vec<String>)> {
        let mut dir = self.root;
        let mut found: Vec<String> = Vec::new();
        for i in 0..path.len() {
            let in_it = Damaged::in_directory(&path[..=i]);
            let n = self.find(dir, &path[..=i]).map_err(&in_it)?;
            let b = self.header(n).map_err(&in_it)?;
            if self.sec_type(&b) == ST_SOFTLINK {
                let (raw, target) = self.target(&b, &found)?;
                if hops >= MAX_SOFT {
                    return Err(broken(&raw));
                }
                let target: Vec<&str> = target.iter().map(String::as_str).collect();
                (dir, found) = self.resolve_links(&target, hops + 1).map_err(|_| broken(&raw))?;
            } else {
                dir = self.dir_block(n).map_err(&in_it)?;
                found.push(path[i].to_string());
            }
        }
        Ok((dir, found))
    }

    /// What the soft link `b` in the directory `from` has, and the path that is on this volume.
    fn target(&self, b: &[u8], from: &[String]) -> io::Result<(String, Vec<String>)> {
        let text = &b[24..];
        let raw = latin1(&text[..text.iter().position(|&c| c == 0).unwrap_or(text.len())]);
        let (mut path, rest) = match raw.split_once(':') {
            Some((volume, rest)) => {
                let name = latin1(&self.name(&self.header(self.root)?));
                if !volume.is_empty() && ![&name, &self.device].iter().any(|n| n.to_lowercase() == volume.to_lowercase()) {
                    return Err(broken(&raw));
                }
                (Vec::new(), rest)
            }
            None => (from.to_vec(), raw.as_str()),
        };
        // As in AmigaDOS, an empty name is the directory above.
        let mut names = rest.split('/').peekable();
        while let Some(n) = names.next() {
            if !n.is_empty() {
                path.push(n.to_string());
            } else if names.peek().is_some() && path.pop().is_none() {
                return Err(broken(&raw));
            }
        }
        Ok((raw, path))
    }

    /// The entry block for the last name of `path` in directory `dir`.
    fn find(&self, dir: u32, path: &[&str]) -> io::Result<u32> {
        let name = path.last().unwrap();
        let not_found = || err(io::ErrorKind::NotFound, "not found");
        let Ok(b) = amiga_name(name, MAX_NAME) else {
            return Err(not_found());
        };
        self.lookup(dir, &b, &path[..path.len() - 1])?.ok_or_else(not_found)
    }

    /// The parent directory block and entry block for `path`.
    fn resolve(&self, path: &[&str]) -> io::Result<(u32, u32)> {
        let parent = self.resolve_dir(&path[..path.len() - 1])?;
        Ok((parent, self.find(parent, path)?))
    }

    fn entry(&self, b: &[u8]) -> io::Result<Entry> {
        let kind = match self.sec_type(b) {
            ST_ROOT | ST_USERDIR => Kind::Dir,
            ST_FILE => Kind::File,
            ST_SOFTLINK => Kind::SoftLink,
            t @ (ST_LINKDIR | ST_LINKFILE) => Kind::HardLink { dir: t == ST_LINKDIR },
            _ => return Err(Damaged::file(Some(format!("block {}", get(b, 1))))),
        };
        // AmigaDOS displays a hard link with its target's size, date and
        // protection.
        let target = match kind {
            Kind::HardLink { .. } => &self.header(self.back(b, REAL_ENTRY))?,
            _ => b,
        };
        let size = if self.sec_type(target) == ST_FILE { self.back(target, BYTE_SIZE) as u64 } else { 0 };
        let c = self.at(COMMENT) * 4;
        let comment = if self.sec_type(b) == ST_ROOT {
            String::new()
        } else {
            latin1(&b[c + 1..c + 1 + (b[c] as usize).min(MAX_COMMENT)])
        };
        Ok(Entry {
            name: latin1(&self.name(b)),
            kind,
            size,
            attributes: fs::Attributes::Amiga(Attributes {
                protection: if self.sec_type(b) == ST_ROOT { 0 } else { self.back(target, PROTECT) },
                own: if self.sec_type(b) == ST_ROOT { 0 } else { self.back(b, PROTECT) },
                date: self.date(target),
                comment,
            }),
        })
    }

    /// A file's data blocks in order, and its extension blocks.
    fn file_blocks(&self, h: &[u8]) -> io::Result<(Vec<u32>, Vec<u32>)> {
        match self.walk_file(h)? {
            (data, ext, None) => Ok((data, ext)),
            (_, _, Some(e)) => Err(e),
        }
    }

    /// The same, which stops at an extension block that is linked to a second time or isn't on the
    /// disk, and leaves out each data block that isn't, and the error for one of those.
    fn walk_file(&self, h: &[u8]) -> io::Result<(Vec<u32>, Vec<u32>, Option<io::Error>)> {
        let on_disk = |b: u32| (self.dev.reserved..self.blocks).contains(&b);
        let off_disk = |b: u32| Damaged::file(Some(format!("block {b}")));
        let mut seen = HashSet::from([get(h, 1)]);
        let mut data = Vec::new();
        let mut ext = Vec::new();
        let mut wrong = None;
        let mut b = h.to_vec();
        loop {
            let count = (get(&b, 2) as usize).min(self.hash_size);
            for i in 0..count {
                match get(&b, self.at(51) - i) {
                    p if on_disk(p) => data.push(p),
                    p => wrong = Some(off_disk(p)),
                }
            }
            let next = self.back(&b, EXTENSION);
            if next == 0 {
                return Ok((data, ext, wrong));
            }
            if !on_disk(next) {
                return Ok((data, ext, Some(off_disk(next))));
            }
            if !seen.insert(next) {
                return Ok((data, ext, Some(Damaged::file(None))));
            }
            ext.push(next);
            b = self.header(next)?;
        }
    }

    /// The blocks that are freed with a file's contents, which no directory has any more. A file
    /// that loops, or has a link off the disk, is damaged and can run into another file, so none of
    /// its blocks that the volume still uses is freed. None is freed if the volume can't all be
    /// read.
    fn freed_with(&self, h: &[u8]) -> io::Result<Vec<u32>> {
        let (mut freed, ext, wrong) = self.walk_file(h)?;
        freed.extend(ext);
        if wrong.is_some() {
            match self.used_blocks() {
                Ok(used) => freed.retain(|b| !used.contains(b)),
                Err(_) => freed.clear(),
            }
        }
        Ok(freed)
    }

    /// The blocks of the bitmap and of everything in a directory.
    fn used_blocks(&self) -> io::Result<HashSet<u32>> {
        let mut used = HashSet::from([self.root]);
        used.extend(self.bitmap.iter().flat_map(|b| b.blocks.iter().copied()));
        let mut ext = self.back(&self.header(self.root)?, BM_EXT);
        while ext != 0 && used.insert(ext) {
            ext = get(&self.read_block(ext)?, self.longs - 1);
        }
        let (mut headers, mut dirs) = (HashSet::new(), vec![self.root]);
        while let Some(dir) = dirs.pop() {
            let d = self.header(dir)?;
            for slot in 0..self.hash_size {
                let mut n = get(&d, self.slot_long(slot));
                while n != 0 && headers.insert(n) {
                    let h = self.header(n)?;
                    used.insert(n);
                    match self.sec_type(&h) {
                        ST_USERDIR => dirs.push(n),
                        ST_FILE => {
                            let (data, ext, _) = self.walk_file(&h)?;
                            used.extend(data.into_iter().chain(ext));
                        }
                        _ => {}
                    }
                    n = self.back(&h, HASH_CHAIN);
                }
            }
        }
        Ok(used)
    }

    fn data_size(&self) -> usize {
        self.dev.block_size() - if self.ofs { OFS_HEADER } else { 0 }
    }

    fn check_writable(&self) -> io::Result<()> {
        if self.writable {
            Ok(())
        } else {
            Err(err(
                io::ErrorKind::ReadOnlyFilesystem,
                "the volume needs validating. Boot the Amiga so AmigaDOS validates it",
            ))
        }
    }

    /// Sets the root's bitmap flag, and the volume's date when setting it.
    fn set_valid(&self, valid: bool) -> io::Result<()> {
        let mut r = self.header(self.root)?;
        self.set_back(&mut r, BM_FLAG, if valid { u32::MAX } else { 0 });
        if valid {
            self.set_date(&mut r, DISK_DATE, DateStamp::now());
        }
        self.write_header(self.root, &mut r)
    }

    /// Where `n` goes in the hash chain for `name` in `dir`, keeping the chain
    /// in ascending block order: the link to point at `n` and the block `n`
    /// points on to.
    fn chain_position(&self, dir: u32, name: &[u8], n: u32) -> io::Result<(Link, u32)> {
        let slot = self.hash(name);
        let d = self.header(dir)?;
        let mut link = Link::Slot(dir, slot);
        let mut next = get(&d, self.slot_long(slot));
        while next != 0 && next < n {
            link = Link::Next(next);
            next = self.back(&self.header(next)?, HASH_CHAIN);
        }
        Ok((link, next))
    }

    /// The link that points at `n` in the hash chain for `name` in `dir`.
    fn link_to(&self, dir: u32, name: &[u8], n: u32) -> io::Result<Link> {
        let slot = self.hash(name);
        let d = self.header(dir)?;
        let mut link = Link::Slot(dir, slot);
        let mut cur = get(&d, self.slot_long(slot));
        let mut steps = 0;
        while cur != n {
            if cur == 0 || steps > self.blocks {
                return Err(Damaged::file(Some(format!("block {n}"))));
            }
            link = Link::Next(cur);
            cur = self.back(&self.header(cur)?, HASH_CHAIN);
            steps += 1;
        }
        Ok(link)
    }

    /// Points `link` at `to`. A directory's slot is written with the
    /// directory's new date.
    fn point(&self, link: Link, to: u32, date: DateStamp) -> io::Result<()> {
        match link {
            Link::Slot(dir, slot) => {
                let mut d = self.header(dir)?;
                put(&mut d, self.slot_long(slot), to);
                self.set_date(&mut d, DATE, date);
                self.write_header(dir, &mut d)
            }
            Link::Next(n) => {
                let mut b = self.header(n)?;
                self.set_back(&mut b, HASH_CHAIN, to);
                self.write_header(n, &mut b)
            }
        }
    }

    /// Writes `dir`'s date unless `link` already did.
    fn touch(&self, dir: u32, link: Link, date: DateStamp) -> io::Result<()> {
        if matches!(link, Link::Slot(d, _) if d == dir) {
            return Ok(());
        }
        let mut d = self.header(dir)?;
        self.set_date(&mut d, DATE, date);
        self.write_header(dir, &mut d)
    }

    fn bitmap(&mut self) -> io::Result<&mut Bitmap> {
        if self.bitmap.is_none() {
            let r = self.header(self.root)?;
            let mut blocks: Vec<u32> = (0..ROOT_BITMAPS)
                .map(|i| get(&r, self.at(BM_PAGES) + i))
                .take_while(|&b| b != 0)
                .collect();
            let mut ext = self.back(&r, BM_EXT);
            while ext != 0 {
                let e = self.read_block(ext)?;
                blocks.extend((0..self.longs - 1).map(|i| get(&e, i)).take_while(|&b| b != 0));
                ext = get(&e, self.longs - 1);
                if blocks.len() as u32 > self.blocks {
                    return Err(err(io::ErrorKind::InvalidData, "the bitmap's extension blocks loop"));
                }
            }
            let bits = (self.blocks - self.dev.reserved) as usize;
            if blocks.len() * (self.longs - 1) * 32 < bits {
                return Err(err(io::ErrorKind::InvalidData, "the bitmap is too short"));
            }
            self.bitmap = Some(Bitmap {
                blocks,
                data: HashMap::new(),
                dirty: BTreeSet::new(),
            });
        }
        Ok(self.bitmap.as_mut().unwrap())
    }

    fn bitmap_block(&mut self, k: usize) -> io::Result<&mut Vec<u8>> {
        self.bitmap()?;
        let bm = self.bitmap.as_mut().unwrap();
        if !bm.data.contains_key(&k) {
            let b = self.dev.read(bm.blocks[k], 1)?;
            if sum(&b, self.longs) != 0 {
                return Err(err(io::ErrorKind::InvalidData, format!("bitmap block {} is damaged", bm.blocks[k])));
            }
            bm.data.insert(k, b);
        }
        Ok(bm.data.get_mut(&k).unwrap())
    }

    fn bit_place(&self, block: u32) -> (usize, usize, u32) {
        let i = (block - self.dev.reserved) as usize;
        let per = (self.longs - 1) * 32;
        (i / per, 1 + i % per / 32, 1 << (i % 32))
    }

    fn is_free(&mut self, block: u32) -> io::Result<bool> {
        let (k, l, bit) = self.bit_place(block);
        Ok(get(self.bitmap_block(k)?, l) & bit != 0)
    }

    fn set_free(&mut self, block: u32, free: bool) -> io::Result<()> {
        let (k, l, bit) = self.bit_place(block);
        let b = self.bitmap_block(k)?;
        let v = get(b, l);
        put(b, l, if free { v | bit } else { v & !bit });
        self.bitmap.as_mut().unwrap().dirty.insert(k);
        Ok(())
    }

    /// Marks `count` free blocks used in memory, searching from the root
    /// onwards. Fails without changing anything if there aren't enough.
    fn allocate(&mut self, count: usize) -> io::Result<Vec<u32>> {
        let first = self.dev.reserved;
        let mut found = Vec::with_capacity(count);
        let mut b = self.root;
        for _ in first..self.blocks {
            if found.len() == count {
                break;
            }
            if self.is_free(b)? {
                found.push(b);
            }
            b = if b + 1 == self.blocks { first } else { b + 1 };
        }
        if found.len() < count {
            return Err(err(io::ErrorKind::StorageFull, "the volume is full"));
        }
        for &b in &found {
            self.set_free(b, false)?;
        }
        Ok(found)
    }

    fn free(&mut self, blocks: &[u32]) -> io::Result<()> {
        for &b in blocks {
            self.set_free(b, true)?;
        }
        Ok(())
    }

    /// Writes the bitmap blocks changed in memory.
    fn flush_bitmap(&mut self) -> io::Result<()> {
        let longs = self.longs;
        let dev = self.dev.clone();
        let bm = self.bitmap()?;
        while let Some(k) = bm.dirty.pop_first() {
            let b = bm.data.get_mut(&k).unwrap();
            checksum(b, longs, 0);
            dev.write(bm.blocks[k], b)?;
        }
        Ok(())
    }

    /// Drops bitmap changes not yet written.
    fn discard_bitmap(&mut self) {
        if let Some(bm) = &mut self.bitmap {
            for k in std::mem::take(&mut bm.dirty) {
                bm.data.remove(&k);
            }
        }
    }

    /// Runs a change with the root's bitmap flag clear. `f` sets `committing`
    /// before its first write that the rest of the change must follow. A
    /// failure before that discards the bitmap changes and sets the flag
    /// again. A failure after it leaves the flag clear.
    fn change(&mut self, f: impl FnOnce(&mut Self, &mut bool) -> io::Result<()>) -> io::Result<()> {
        self.check_writable()?;
        if let Err(e) = self.set_valid(false) {
            self.discard_bitmap();
            return Err(e);
        }
        let mut committing = false;
        match f(self, &mut committing) {
            Ok(()) => self.set_valid(true),
            Err(e) => {
                if !committing {
                    self.discard_bitmap();
                    self.set_valid(true)?;
                } else {
                    self.writable = false;
                }
                Err(e)
            }
        }
    }

    /// The parent's block, the name and the existing entry for a new entry
    /// at `path`.
    fn new_entry(&self, path: &[&str]) -> io::Result<(u32, Vec<u8>, Option<u32>)> {
        let Some((last, dirs)) = path.split_last() else {
            return Err(err(io::ErrorKind::InvalidInput, "the root already exists"));
        };
        let name = amiga_name(last, MAX_NAME)?;
        let parent = self.resolve_dir(dirs)?;
        let existing = self.lookup(parent, &name, dirs)?;
        Ok((parent, name, existing))
    }

    /// Takes the entry `n`, with header `b`, out of the directory `parent`. A file or
    /// directory with hard links passes to the first of them, which it replaces. Returns the
    /// blocks to free.
    fn remove(&self, parent: u32, n: u32, b: &[u8], date: DateStamp) -> io::Result<Vec<u32>> {
        self.end_loop(parent, self.hash(&self.name(b)))?;
        let link = self.link_to(parent, &self.name(b), n)?;
        self.point(link, self.back(&self.header(n)?, HASH_CHAIN), date)?;
        self.touch(parent, link, date)?;
        match self.sec_type(b) {
            ST_LINKDIR | ST_LINKFILE => {
                self.unchain(self.back(b, REAL_ENTRY), n)?;
                Ok(vec![n])
            }
            _ if self.back(b, NEXT_LINK) != 0 => {
                let l = self.back(b, NEXT_LINK);
                let lb = self.header(l)?;
                let (to, name) = (self.back(&lb, PARENT), self.name(&lb));
                let mut h = self.header(n)?;
                self.set_name(&mut h, &name);
                self.set_back(&mut h, PARENT, to);
                self.set_back(&mut h, NEXT_LINK, self.back(&lb, NEXT_LINK));
                // The file is in its new place before the link is out of it.
                self.end_loop(to, self.hash(&name))?;
                let (link, next) = self.chain_position(to, &name, n)?;
                self.set_back(&mut h, HASH_CHAIN, next);
                self.write_header(n, &mut h)?;
                self.point(link, n, date)?;
                self.touch(to, link, date)?;
                let link = self.link_to(to, &name, l)?;
                self.point(link, self.back(&self.header(l)?, HASH_CHAIN), date)?;
                self.touch(to, link, date)?;
                Ok(vec![l])
            }
            _ => self.blocks_of(n, b),
        }
    }

    /// Takes the hard link `n` out of the list of `target`'s links.
    fn unchain(&self, target: u32, n: u32) -> io::Result<()> {
        let mut at = target;
        for _ in 0..self.blocks {
            let mut h = self.header(at)?;
            let next = self.back(&h, NEXT_LINK);
            if next == n {
                let after = self.back(&self.header(n)?, NEXT_LINK);
                self.set_back(&mut h, NEXT_LINK, after);
                return self.write_header(at, &mut h);
            }
            if next == 0 {
                break;
            }
            at = next;
        }
        Err(Damaged::file(Some(format!("block {n}"))))
    }

    /// The blocks a file or empty directory uses.
    fn blocks_of(&self, n: u32, b: &[u8]) -> io::Result<Vec<u32>> {
        let mut v = vec![n];
        if self.sec_type(b) == ST_FILE {
            v.extend(self.freed_with(b)?);
        }
        Ok(v)
    }

    fn is_empty_dir(&self, b: &[u8]) -> bool {
        (0..self.hash_size).all(|s| get(b, self.slot_long(s)) == 0)
    }

    fn new_header(&self, n: u32, parent: u32, name: &[u8], sec_type: i32, attributes: &Attributes) -> Vec<u8> {
        let mut b = vec![0u8; self.dev.block_size()];
        put(&mut b, 0, T_HEADER);
        put(&mut b, 1, n);
        self.set_date(&mut b, DATE, attributes.date);
        self.set_name(&mut b, name);
        // `entry` reads a comment as Latin-1, one byte for each character.
        let comment: Vec<u8> = attributes.comment.chars().take(MAX_COMMENT).map(|c| c as u8).collect();
        let at = self.at(COMMENT) * 4;
        b[at] = comment.len() as u8;
        b[at + 1..at + 1 + comment.len()].copy_from_slice(&comment);
        self.set_back(&mut b, PROTECT, attributes.protection);
        self.set_back(&mut b, PARENT, parent);
        self.set_back(&mut b, SEC_TYPE, sec_type as u32);
        b
    }

    /// Writes the data blocks `blocks` of file header `header` from `size`
    /// bytes of `from`.
    fn write_data(&self, new: &mut NewBlocks, header: u32, blocks: &[u32], size: u64, from: &mut dyn Read) -> io::Result<()> {
        let mut left = size;
        for (seq, &block) in blocks.iter().enumerate() {
            stop::check()?;
            let mut b = vec![0u8; self.dev.block_size()];
            let n = left.min(self.data_size() as u64) as usize;
            let start = if self.ofs { OFS_HEADER } else { 0 };
            from.read_exact(&mut b[start..start + n])?;
            left -= n as u64;
            if self.ofs {
                put(&mut b, 0, T_DATA);
                put(&mut b, 1, header);
                put(&mut b, 2, seq as u32 + 1);
                put(&mut b, 3, n as u32);
                put(&mut b, 4, blocks.get(seq + 1).copied().unwrap_or(0));
                checksum(&mut b, self.longs, 5);
            }
            new.add(block, b)?;
        }
        Ok(())
    }

    /// Puts up to one table's worth of `data` into header or extension block
    /// `b`.
    fn set_table(&self, b: &mut [u8], data: &[u32]) {
        put(b, 2, data.len() as u32);
        for (i, &d) in data.iter().enumerate() {
            put(b, self.at(51) - i, d);
        }
    }
}

impl Filesystem for Ffs {
    fn volume(&mut self) -> io::Result<Volume> {
        let r = self.header(self.root)?;
        Ok(Volume {
            name: latin1(&self.name(&r)),
            starts_path: true,
            filesystem: None,
            id: None,
            block_size: self.dev.block_size() as u32,
            unit: Unit::Bytes,
        })
    }

    fn rules(&self) -> Rules {
        Rules { form: "AmigaDOS", keeps_order: false, directories: Directories::Any }
    }

    fn free_blocks(&mut self) -> io::Result<u64> {
        let bits = (self.blocks - self.dev.reserved) as usize;
        let per = (self.longs - 1) * 32;
        let mut free = 0u64;
        for k in 0..bits.div_ceil(per) {
            stop::check()?;
            let b = self.bitmap_block(k)?;
            for l in 1..b.len() / 4 {
                let first = k * per + (l - 1) * 32;
                if first >= bits {
                    break;
                }
                let mut v = get(b, l);
                if bits - first < 32 {
                    v &= (1u32 << (bits - first)) - 1;
                }
                free += v.count_ones() as u64;
            }
        }
        Ok(free)
    }

    fn stat(&mut self, path: &[&str]) -> io::Result<Entry> {
        if path.is_empty() {
            let root = self.header(self.root).and_then(|b| self.entry(&b));
            return root.map_err(Damaged::in_directory(path));
        }
        let (_, n) = self.resolve(path)?;
        self.entry(&self.header(n)?)
    }

    fn end_loops(&mut self, on: bool) {
        self.ending = on;
    }

    fn directory_id(&mut self, dir: &[&str]) -> io::Result<u32> {
        self.resolve_dir(dir)
    }

    fn list(&mut self, dir: &[&str]) -> io::Result<Vec<Entry>> {
        let at = self.resolve_dir(dir)?;
        let in_it = Damaged::in_directory(dir);
        let d = self.header(at).map_err(&in_it)?;
        let mut out = Vec::new();
        for s in 0..self.hash_size {
            let mut n = get(&d, self.slot_long(s));
            while n != 0 {
                stop::check()?;
                let b = self.header(n).map_err(&in_it)?;
                out.push((n, self.entry(&b).map_err(&in_it)?));
                n = self.back(&b, HASH_CHAIN);
                if out.len() as u32 > self.blocks {
                    return Err(in_it(Damaged::file(None)));
                }
            }
        }
        // AmigaDOS goes through a directory by block number.
        out.sort_by_key(|e| e.0);
        Ok(out.into_iter().map(|e| e.1).collect())
    }

    fn on_disk(&mut self, _dir: &[&str], typed: &str) -> io::Result<String> {
        Ok(typed.to_string())
    }

    fn follow(&mut self, path: &[&str]) -> io::Result<Option<Vec<String>>> {
        let Some((last, dirs)) = path.split_last() else { return Ok(None) };
        let (mut dir, mut found) = self.resolve_links(dirs, 0)?;
        let mut name = last.to_string();
        let mut first: Option<String> = None;
        for hops in 0.. {
            let b = match self.find(dir, &[name.as_str()]) {
                Ok(n) => self.header(n)?,
                Err(e) => return match first {
                    Some(raw) => Err(broken(&raw)),
                    None => Err(e),
                },
            };
            if self.sec_type(&b) != ST_SOFTLINK {
                if first.is_none() {
                    return Ok(None);
                }
                break;
            }
            let (raw, mut target) = self.target(&b, &found)?;
            let raw = first.get_or_insert(raw).clone();
            if hops >= MAX_SOFT {
                return Err(broken(&raw));
            }
            // The volume's root.
            let Some(n) = target.pop() else {
                return Ok(Some(target));
            };
            name = n;
            let to: Vec<&str> = target.iter().map(String::as_str).collect();
            (dir, found) = self.resolve_links(&to, hops + 1).map_err(|_| broken(&raw))?;
        }
        found.push(name);
        Ok(Some(found))
    }

    fn read(&mut self, file: &[&str], to: &mut dyn Write) -> io::Result<()> {
        if file.is_empty() {
            return Err(err(io::ErrorKind::IsADirectory, "is a directory"));
        }
        let (_, n) = self.resolve(file)?;
        let mut h = self.header(n)?;
        if self.sec_type(&h) == ST_LINKFILE {
            h = self.header(self.back(&h, REAL_ENTRY))?;
        }
        match self.sec_type(&h) {
            ST_FILE => {}
            ST_SOFTLINK => return Err(broken(&self.target(&h, &[])?.0)),
            _ => return Err(err(io::ErrorKind::IsADirectory, "is a directory")),
        }
        let (blocks, _) = self.file_blocks(&h)?;
        let bs = self.dev.block_size();
        let mut left = self.back(&h, BYTE_SIZE) as u64;
        let mut i = 0;
        while i < blocks.len() && left > 0 {
            stop::check()?;
            let mut run = 1;
            while i + run < blocks.len() && run < RUN && blocks[i + run] == blocks[i] + run as u32 {
                run += 1;
            }
            let buf = self.dev.read(blocks[i], run)?;
            for b in buf.chunks(bs) {
                let data = if self.ofs {
                    if get(b, 0) != T_DATA || sum(b, self.longs) != 0 {
                        return Err(Damaged::file(None));
                    }
                    &b[OFS_HEADER..OFS_HEADER + (get(b, 3) as usize).min(bs - OFS_HEADER)]
                } else {
                    b
                };
                let n = (data.len() as u64).min(left) as usize;
                to.write_all(&data[..n])?;
                left -= n as u64;
            }
            i += run;
        }
        if left > 0 {
            return Err(Damaged::file(None));
        }
        Ok(())
    }

    fn create(&mut self, file: &[&str], size: u64, from: &mut dyn Read, attributes: &fs::Attributes) -> io::Result<()> {
        self.check_writable()?;
        let (parent, name, existing) = self.new_entry(file)?;
        if existing.is_some() {
            // The new header takes the old one's place, and a loop would lead to the old one.
            self.end_loop(parent, self.hash(&name))?;
        }
        let mut old = None;
        // A file with hard links keeps its header block, which they point at.
        let mut kept = None;
        if let Some(e) = existing {
            let b = self.header(e)?;
            match self.sec_type(&b) {
                ST_FILE | ST_SOFTLINK if self.back(&b, NEXT_LINK) == 0 => old = Some((e, b)),
                ST_FILE | ST_SOFTLINK => kept = Some((e, b)),
                ST_LINKFILE => {
                    let at = self.back(&b, REAL_ENTRY);
                    kept = Some((at, self.header(at)?));
                }
                _ => return Err(err(io::ErrorKind::IsADirectory, "is a directory")),
            }
        }
        if size > u32::MAX as u64 {
            return Err(err(io::ErrorKind::FileTooLarge, "files can be a maximum of 4 GiB less 1 byte"));
        }
        let data_count = size.div_ceil(self.data_size() as u64) as usize;
        let ext_count = data_count.saturating_sub(self.hash_size).div_ceil(self.hash_size);
        let new_header = kept.is_none() as usize;
        let blocks = self.allocate(new_header + data_count + ext_count)?;
        let header = kept.as_ref().map_or_else(|| blocks[0], |(at, _)| *at);
        let data = blocks[new_header..new_header + data_count].to_vec();
        let ext = blocks[new_header + data_count..].to_vec();
        let parent_date = DateStamp::now();
        self.change(|fs, committing| {
            let mut new = NewBlocks::new(&fs.dev);
            let tables: Vec<&[u32]> = data.chunks(fs.hash_size).collect();
            for (k, &e) in ext.iter().enumerate() {
                let mut b = vec![0u8; fs.dev.block_size()];
                put(&mut b, 0, T_LIST);
                put(&mut b, 1, e);
                fs.set_table(&mut b, tables[k + 1]);
                fs.set_back(&mut b, PARENT, header);
                fs.set_back(&mut b, EXTENSION, ext.get(k + 1).copied().unwrap_or(0));
                fs.set_back(&mut b, SEC_TYPE, ST_FILE as u32);
                fs.hold_header(&mut new, e, b);
            }
            let mut h = fs.new_header(header, parent, &name, ST_FILE, &Attributes::of(attributes));
            fs.set_table(&mut h, tables.first().copied().unwrap_or(&[]));
            put(&mut h, 4, data.first().copied().unwrap_or(0));
            fs.set_back(&mut h, BYTE_SIZE, size as u32);
            fs.set_back(&mut h, EXTENSION, ext.first().copied().unwrap_or(0));
            if let Some((_, kb)) = &kept {
                let name = fs.name(kb);
                fs.set_name(&mut h, &name);
                for back in [PARENT, HASH_CHAIN, NEXT_LINK] {
                    fs.set_back(&mut h, back, fs.back(kb, back));
                }
                fs.write_data(&mut new, header, &data, size, from)?;
                new.finish()?;
                *committing = true;
                fs.flush_bitmap()?;
                fs.write_header(header, &mut h)?;
                fs.touch(parent, Link::Next(header), parent_date)?;
                if fs.sec_type(kb) == ST_FILE {
                    let freed = fs.freed_with(kb)?;
                    fs.free(&freed)?;
                }
                return fs.flush_bitmap();
            }
            let link = match &old {
                Some((e, ob)) => {
                    fs.set_back(&mut h, HASH_CHAIN, fs.back(ob, HASH_CHAIN));
                    fs.link_to(parent, &name, *e).map_err(Damaged::in_directory(&file[..file.len() - 1]))?
                }
                None => {
                    let (link, next) = fs.chain_position(parent, &name, header).map_err(Damaged::in_directory(&file[..file.len() - 1]))?;
                    fs.set_back(&mut h, HASH_CHAIN, next);
                    link
                }
            };
            fs.hold_header(&mut new, header, h);
            fs.write_data(&mut new, header, &data, size, from)?;
            new.finish()?;
            *committing = true;
            fs.flush_bitmap()?;
            fs.point(link, header, parent_date)?;
            fs.touch(parent, link, parent_date)?;
            if let Some((e, ob)) = &old {
                let freed = fs.blocks_of(*e, ob)?;
                fs.free(&freed)?;
                fs.flush_bitmap()?;
            }
            Ok(())
        })
    }

    fn mkdir(&mut self, dir: &[&str], attributes: &fs::Attributes) -> io::Result<()> {
        self.check_writable()?;
        let (parent, name, existing) = self.new_entry(dir)?;
        if existing.is_some() {
            return Err(err(io::ErrorKind::AlreadyExists, "already exists"));
        }
        let attributes = Attributes::of(attributes);
        let date = attributes.date;
        let n = self.allocate(1)?[0];
        self.change(|fs, committing| {
            let mut h = fs.new_header(n, parent, &name, ST_USERDIR, &attributes);
            let (link, next) = fs.chain_position(parent, &name, n).map_err(Damaged::in_directory(&dir[..dir.len() - 1]))?;
            fs.set_back(&mut h, HASH_CHAIN, next);
            fs.write_header(n, &mut h)?;
            *committing = true;
            fs.flush_bitmap()?;
            fs.point(link, n, date)?;
            fs.touch(parent, link, date)
        })
    }

    fn delete(&mut self, path: &[&str]) -> io::Result<()> {
        self.check_writable()?;
        if path.is_empty() {
            return Err(err(io::ErrorKind::InvalidInput, "cannot delete the root directory"));
        }
        let (parent, n) = self.resolve(path)?;
        let b = self.header(n)?;
        if self.sec_type(&b) == ST_USERDIR && !self.is_empty_dir(&b) {
            return Err(err(io::ErrorKind::DirectoryNotEmpty, "directory not empty"));
        }
        // A damaged file is found before anything is written.
        if self.back(&b, NEXT_LINK) == 0 && self.sec_type(&b) == ST_FILE {
            self.walk_file(&b)?;
        }
        self.bitmap()?;
        let date = DateStamp::now();
        self.change(|fs, committing| {
            fs.link_to(parent, &fs.name(&b), n).map_err(Damaged::in_directory(&path[..path.len() - 1]))?;
            *committing = true;
            let blocks = fs.remove(parent, n, &b, date)?;
            fs.free(&blocks)?;
            fs.flush_bitmap()
        })
    }

    fn rename(&mut self, from: &[&str], to: &[&str]) -> io::Result<()> {
        self.check_writable()?;
        if from.is_empty() {
            return Err(err(io::ErrorKind::InvalidInput, "the root can't be moved"));
        }
        let (old_parent, n) = self.resolve(from)?;
        let b = self.header(n)?;
        let (new_parent, name, existing) = self.new_entry(to)?;
        if self.sec_type(&b) == ST_USERDIR {
            let mut d = new_parent;
            while d != self.root {
                if d == n {
                    return Err(err(io::ErrorKind::InvalidInput, "a directory can't be moved into itself"));
                }
                d = self.back(&self.header(d)?, PARENT);
            }
        }
        let replaced = match existing {
            Some(e) if e != n => {
                let eb = self.header(e)?;
                let is_dir = |b: &[u8]| matches!(self.sec_type(b), ST_USERDIR | ST_LINKDIR);
                if is_dir(&eb) || is_dir(&b) {
                    return Err(err(io::ErrorKind::AlreadyExists, "already exists"));
                }
                let file = |at, b: &[u8]| if self.sec_type(b) == ST_LINKFILE { self.back(b, REAL_ENTRY) } else { at };
                if file(e, &eb) == file(n, &b) {
                    return Err(err(io::ErrorKind::InvalidInput, "source and destination are the same"));
                }
                Some((e, eb))
            }
            _ => None,
        };
        let old_name = self.name(&b);
        // A loop would still lead to the entry where it was.
        self.end_loop(old_parent, self.hash(&old_name))?;
        self.bitmap()?;
        let date = DateStamp::now();
        self.change(|fs, committing| {
            if let Some((e, eb)) = &replaced {
                fs.link_to(new_parent, &name, *e).map_err(Damaged::in_directory(&to[..to.len() - 1]))?;
                *committing = true;
                let freed = fs.remove(new_parent, *e, eb, date)?;
                fs.free(&freed)?;
            }
            let old = fs.link_to(old_parent, &old_name, n).map_err(Damaged::in_directory(&from[..from.len() - 1]))?;
            // The one it replaces can have been next in its hash chain.
            let mut h = fs.header(n)?;
            let after = fs.back(&h, HASH_CHAIN);
            fs.set_name(&mut h, &name);
            fs.set_back(&mut h, PARENT, new_parent);
            if old_parent == new_parent && fs.hash(&old_name) == fs.hash(&name) {
                // It stays where it is in its chain.
                *committing = true;
                fs.write_header(n, &mut h)?;
                fs.touch(new_parent, Link::Next(n), date)?;
            } else {
                // A header has one link to the next in its chain, so it can't be in two
                // chains. A copy of it is in the new one while it moves.
                let (link, next) = fs.chain_position(new_parent, &name, n)?;
                fs.set_back(&mut h, HASH_CHAIN, next);
                let copy = fs.allocate(1)?[0];
                let mut c = h.clone();
                put(&mut c, 1, copy);
                fs.write_header(copy, &mut c)?;
                *committing = true;
                fs.flush_bitmap()?;
                fs.point(link, copy, date)?;
                fs.touch(new_parent, link, date)?;
                fs.point(old, after, date)?;
                fs.touch(old_parent, old, date)?;
                fs.write_header(n, &mut h)?;
                fs.point(link, n, date)?;
                fs.free(&[copy])?;
            }
            fs.flush_bitmap()
        })
    }

    fn listing(&mut self, dir: &[&str], only: Only, typed: &str, today: NaiveDate) -> io::Result<Vec<String>> {
        let Only::Name(name) = only else {
            // KEPT: the error for a directory doesn't have its path.
            let entries = self.list(dir).map_err(WithoutPath::wrap)?;
            return Ok(list::list(typed, &entries, today));
        };
        let e = self.stat(&[dir, &[name]].concat())?;
        // List displays a file with the name that was typed.
        let (dir, name) = typed.rfind([':', '/']).map_or(("", typed), |at| typed.split_at(at + 1));
        let dir = dir.strip_suffix('/').unwrap_or(dir);
        Ok(list::list(dir, &[Entry { name: name.to_string(), ..e }], today))
    }

    fn shown(&self, name: &str) -> String {
        name.to_string()
    }

    fn is_same(&self, a: &str, b: &str) -> bool {
        a.to_lowercase() == b.to_lowercase()
    }

    fn is_volume(&self, _: &str, _: &str) -> bool {
        false
    }

    fn path(&mut self, from: &[&str], typed: &str) -> Result<Vec<String>, WrongPath> {
        fs::split(from, typed)
    }

    fn patterns(&mut self) -> Option<&mut dyn Patterns> {
        None
    }

    fn validate(&mut self) -> Result<(), PathError> {
        Err((Vec::new(), io::ErrorKind::Unsupported.into()))
    }

    fn new_directory(&self, _: &Typed) -> io::Result<fs::Attributes> {
        Ok(fs::Attributes::Amiga(Attributes::new(DateStamp::now())))
    }

    fn adopt(&self, contents: Vec<u8>, attributes: &fs::Attributes) -> (Vec<u8>, fs::Attributes) {
        (contents, fs::Attributes::Amiga(Attributes::of(attributes)))
    }

    fn pc_directory(&self, name: &str) -> String {
        name.to_string()
    }

    fn to_pc(&self, e: &Entry, to: To, _: &Typed, _: &mut HashSet<PathBuf>) -> Result<Option<PcFile>, String> {
        Ok(Some(PcFile::same(&e.name, to)))
    }

    fn text(&self, _: &Entry, _: &Typed) -> Result<Option<ToPc>, String> {
        Ok(None)
    }

    fn incoming(&self, _: &Path, name: &str, date: DateStamp, _: &Typed) -> Result<Incoming, String> {
        Ok(Incoming::same(name, fs::Attributes::Amiga(Attributes::new(date))))
    }
}

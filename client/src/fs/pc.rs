//! The forms that files have on the PC.

use std::path::{Path, PathBuf};

use super::Attributes;

/// Converts a disk's text to a PC's, a part at a time.
pub type ToPc = fn(&[u8]) -> Vec<u8>;

/// Makes a PC file from all of a disk file's contents.
pub type Whole = Box<dyn Fn(&[u8]) -> Vec<u8>>;

/// Where a file is copied to on the PC.
#[derive(Clone, Copy)]
pub enum To<'a> {
    /// A directory, where the file's name is from its name on the disk.
    Directory(&'a Path),
    /// A file whose name the user chose.
    Chosen(&'a Path),
}

/// A PC file that a file is copied to.
pub struct PcFile {
    pub path: PathBuf,
    pub form: Form,
}

/// The contents of a PC file, from those of the file on the disk.
pub enum Form {
    /// These bytes and then the contents, converted if they are text.
    After(Vec<u8>, Option<ToPc>),
    /// Made from all of the contents.
    Whole(Whole),
}

impl PcFile {
    /// One with the same name and contents as the file on the disk.
    pub fn same(name: &str, to: To) -> Self {
        let path = match to {
            To::Directory(dir) => dir.join(name),
            To::Chosen(path) => path.to_path_buf(),
        };
        Self { path, form: Form::After(Vec::new(), None) }
    }
}

/// A PC file that is copied to a disk.
pub struct Incoming {
    pub name: Name,
    pub attributes: Attributes,
    pub contents: Contents,
}

/// The name of a new file on a disk.
pub enum Name {
    /// One that a disk may not be able to have, from the PC file's name.
    Pc(String),
    /// The disk's own.
    Disk(String),
}

pub enum Contents {
    /// The PC file's but for its first bytes, converted if they are text.
    File { skip: usize, convert: Option<ToPc> },
    Memory(Vec<u8>),
}

impl Incoming {
    /// One with the same name and contents as the PC file.
    pub fn same(name: &str, attributes: Attributes) -> Self {
        Self { name: Name::Disk(name.to_string()), attributes, contents: Contents::File { skip: 0, convert: None } }
    }
}

/// A path in lower case, as two names that differ only in case are one file on
/// some PCs.
pub fn lower(path: &Path) -> PathBuf {
    PathBuf::from(path.to_string_lossy().to_lowercase())
}

pub fn extension(path: &Path) -> String {
    path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default()
}

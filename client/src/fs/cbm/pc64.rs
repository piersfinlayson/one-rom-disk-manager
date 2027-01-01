//! PC64 files, which have a file's name on the disk and a REL file's record
//! length before its contents. The file's type is in the PC file's extension.

use super::{FileType, names};

/// Bytes before the file's contents.
pub const HEADER: usize = 26;

const SIGNATURE: &[u8] = b"C64File\0";

pub fn header(name: &[u8], record_length: u8) -> [u8; HEADER] {
    let mut h = [0; HEADER];
    h[..8].copy_from_slice(SIGNATURE);
    h[8..8 + name.len()].copy_from_slice(name);
    h[25] = record_length;
    h
}

/// The name and record length in a PC64 file's header. None if it isn't one.
pub fn parse(header: &[u8]) -> Option<(String, u8)> {
    if header.len() < HEADER || !header.starts_with(SIGNATURE) {
        return None;
    }
    let name = &header[8..8 + names::MAX];
    let end = name.iter().position(|&b| b == 0).unwrap_or(names::MAX);
    if end == 0 {
        return None;
    }
    Some((names::text(names::unpadded(&name[..end])), header[25]))
}

/// The letter in the extension for a type. None for a type PC64 files can't have.
fn letter(file_type: FileType) -> Option<char> {
    match file_type {
        FileType::Seq => Some('s'),
        FileType::Prg => Some('p'),
        FileType::Usr => Some('u'),
        FileType::Rel => Some('r'),
        FileType::Del | FileType::Partition => None,
    }
}

/// The extension of a PC64 file. `number` separates files whose names are the
/// same on the PC. None for a type PC64 files can't have.
pub fn extension(file_type: FileType, number: u8) -> Option<String> {
    let letter = letter(file_type)?;
    (number < 100).then(|| format!("{letter}{number:02}"))
}

/// The type of file with this extension. None if it isn't a PC64 file's.
pub fn file_type(extension: &str) -> Option<FileType> {
    let (first, digits) = extension.split_at_checked(1)?;
    if digits.len() != 2 || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    [FileType::Seq, FileType::Prg, FileType::Usr, FileType::Rel]
        .into_iter()
        .find(|&t| letter(t).is_some_and(|l| first.eq_ignore_ascii_case(l.encode_utf8(&mut [0]))))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn headers() {
        let h = header(b"LEVELS\xC1", 100);
        assert_eq!(&h[..18], b"C64File\0LEVELS\xC1\0\0\0");
        assert_eq!((h[24], h[25]), (0, 100));
        assert_eq!(parse(&h), Some(("LEVELS\u{C1}".into(), 100)));
        assert_eq!(parse(&header(&[b'X'; 16], 0)), Some(("X".repeat(16), 0)));
        assert_eq!(parse(&h[..25]), None);
        assert_eq!(parse(&[0; HEADER]), None);
        assert_eq!(parse(&header(b"", 0)), None);
    }

    #[test]
    fn extensions() {
        for (t, e) in [(FileType::Prg, "p07"), (FileType::Seq, "s07"), (FileType::Usr, "u07"), (FileType::Rel, "r07")] {
            assert_eq!(extension(t, 7).as_deref(), Some(e));
            assert_eq!(file_type(e), Some(t));
            assert_eq!(file_type(&e.to_uppercase()), Some(t));
        }
        assert_eq!(extension(FileType::Prg, 100), None);
        assert_eq!(extension(FileType::Del, 0), None);
        for e in ["prg", "p0", "p000", "x00", "", "é00"] {
            assert_eq!(file_type(e), None, "{e}");
        }
    }
}

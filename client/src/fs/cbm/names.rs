//! File names on a CBM DOS disk, and the characters a C64 displays them with.
//!
//! A name is up to 16 bytes of PETSCII. In the client it is a string with a
//! character of the same value for each byte, so a name read from one disk is
//! the same on another. `glyph` is the only conversion to what a user sees.

use std::io;

use super::{PAD, err};

/// The most characters in a name.
pub const MAX: usize = 16;

/// Characters DOS uses in commands, so a file with one in its name can't be
/// opened.
const RESERVED: [char; 5] = [',', '*', '?', '=', ':'];

/// The C64's characters from $C0, which are also those from $60. These and
/// `GRAPHICS_A0` are the Unicode versions in the PETSCII-82 table at
/// kreativekorp.com/charset, checked against the C64's character ROM.
const GRAPHICS_C0: [char; 32] = [
    '─', '♠', '\u{1FB72}', '\u{1FB78}', '\u{1FB77}', '\u{1FB76}', '\u{1FB7A}', '\u{1FB71}', '\u{1FB74}', '╮', '╰', '╯',
    '\u{1FB7C}', '╲', '╱', '\u{1FB7D}', '\u{1FB7E}', '●', '\u{1FB7B}', '♥', '\u{1FB70}', '╭', '╳', '○', '♣', '\u{1FB75}',
    '♦', '┼', '\u{1FB8C}', '│', 'π', '◥',
];

/// The C64's characters from $A0, which are also those from $E0. The first is a
/// space.
const GRAPHICS_A0: [char; 32] = [
    ' ', '▌', '▄', '▔', '▁', '▏', '▒', '▕', '\u{1FB8F}', '◤', '\u{1FB87}', '├', '▗', '└', '┐', '▂', '┌', '┴', '┬', '┤',
    '▎', '▍', '\u{1FB88}', '\u{1FB82}', '\u{1FB83}', '▃', '\u{1FB7F}', '▖', '▝', '┘', '▘', '▚',
];

/// The character a C64 displays for a byte of a name after it is switched on,
/// and whether it is reversed, as a control code is.
pub fn glyph(b: u8) -> (char, bool) {
    match b {
        0x00..=0x1F => (glyph(b + 0x40).0, true),
        0x5C => ('£', false),
        0x5E => ('↑', false),
        0x5F => ('←', false),
        0x20..=0x5D => (b as char, false),
        0x60..=0x7F => (GRAPHICS_C0[b as usize - 0x60], false),
        0x80..=0x9F => (GRAPHICS_C0[b as usize - 0x80], true),
        0xA0..=0xBF => (GRAPHICS_A0[b as usize - 0xA0], false),
        0xC0..=0xDF => (GRAPHICS_C0[b as usize - 0xC0], false),
        0xE0..=0xFE => (GRAPHICS_A0[b as usize - 0xE0], false),
        0xFF => ('π', false),
    }
}

/// The name with these bytes.
pub fn text(name: &[u8]) -> String {
    name.iter().map(|&b| b as char).collect()
}

/// The byte of each character. A name has no others.
fn values(name: &str) -> impl Iterator<Item = u8> {
    name.chars().filter_map(|c| u8::try_from(c as u32).ok())
}

/// The bytes of a name. Fails for one a directory can't have.
pub fn bytes(name: &str) -> io::Result<Vec<u8>> {
    let invalid = |why: String| Err(err(io::ErrorKind::InvalidInput, why));
    match name.chars().count() {
        0 => invalid("a name can't be empty".into()),
        n if n > MAX => invalid(format!("names can be a maximum of {MAX} characters")),
        _ => Ok(values(name).collect()),
    }
}

/// A name as it is in a directory entry.
pub fn padded(name: &[u8]) -> [u8; MAX] {
    let mut p = [PAD; MAX];
    p[..name.len()].copy_from_slice(name);
    p
}

/// The bytes of the name in a directory entry. A name ends at the first PAD, as
/// it does for DOS, but always has a character.
pub fn unpadded(name: &[u8]) -> &[u8] {
    let end = name.iter().skip(1).position(|&b| b == PAD).map_or(name.len(), |n| n + 1);
    &name[..end]
}

pub fn display(name: &str) -> String {
    values(name).map(|b| glyph(b).0).collect()
}

/// The character on a C64 for one typed on a PC. A letter in either case is the
/// unshifted one.
fn typed_glyph(c: char) -> char {
    match c {
        '^' => '↑',
        '_' => '←',
        '\\' => '£',
        '\u{A0}' => ' ',
        _ => c.to_ascii_uppercase(),
    }
}

/// Whether `typed` is what `shown` displays, for a name or a title.
pub fn is_typed(shown: &str, typed: &str) -> bool {
    shown.chars().eq(typed.chars().map(typed_glyph))
}

/// The one of `names` that `typed` refers to, by what a C64 displays. A name
/// without reversed characters comes before one with them.
pub fn find<'a>(names: impl Iterator<Item = &'a String> + Clone, typed: &str) -> Option<&'a String> {
    let mut found = names.filter(|n| is_typed(&display(n), typed));
    let first = found.clone().next();
    found.find(|n| values(n).all(|b| !glyph(b).1)).or(first)
}

/// Whether a name as it was typed is a pattern for several.
pub fn is_pattern(typed: &str) -> bool {
    typed.contains(['*', '?'])
}

/// Whether a drive's DOS selects the name `field`, as it is in a directory entry,
/// for the pattern `typed`. `?` is any one character. A `*` is any characters,
/// after which a 1541 and a 1571 ignore the rest. A 1581 compares it with the end
/// of the name if `compares_end` is set. A test compares this with what the drives
/// select.
pub fn selects(typed: &str, field: &[u8; MAX], compares_end: bool) -> bool {
    let same = |c: char, b: u8| b != PAD && glyph(b) == (typed_glyph(c), false);
    // DOS uses no more of a pattern than a name has.
    let pattern: Vec<char> = typed.chars().take(MAX).collect();
    for (i, &b) in field.iter().enumerate() {
        match pattern.get(i) {
            None => return b == PAD,
            Some('*') if !compares_end => return true,
            Some('*') => {
                let end = field.iter().rposition(|&b| b != PAD).map_or(0, |n| n + 1);
                let mut name = field[..end].iter().rev();
                return pattern[i + 1..].iter().rev().all(|&c| {
                    let b = name.next();
                    c == '?' || b.is_some_and(|&b| same(c, b))
                });
            }
            Some('?') if b != PAD => {}
            Some(&c) if c != '?' && same(c, b) => {}
            _ => return false,
        }
    }
    true
}

/// The name of a new file from the one typed.
pub fn new(typed: &str) -> io::Result<String> {
    if typed.contains(RESERVED) {
        return Err(err(io::ErrorKind::InvalidInput, "names can't contain , * ? = or :"));
    }
    // The codes a C64's keyboard has come before the others for the same
    // character.
    let codes = || (0x20..=0x5F).chain(0xC0..=0xDF).chain(0xA0..=0xBF);
    let name = typed
        .chars()
        .map(|c| match codes().find(|&b| glyph(b).0 == typed_glyph(c)) {
            Some(b) => Ok(b as char),
            None => Err(err(io::ErrorKind::InvalidInput, format!("names can't contain {c}"))),
        })
        .collect::<io::Result<String>>()?;
    bytes(&name).map(|_| name)
}

/// The name of a GEOS file as GEOS displays it, which is in ASCII.
pub fn geos(name: &str) -> String {
    values(name).map(|b| if (0x20..0x7F).contains(&b) { b as char } else { '?' }).collect()
}

/// The name for the PC's file, without the type. Shifted letters are in lower
/// case, and a character a PC's file name can't have is `_`.
pub fn pc(name: &str, is_geos: bool) -> String {
    let shown = if is_geos {
        geos(name)
    } else {
        let letter = |b| match b {
            0x5C => '£',
            0x20..=0x5F => b as char,
            0x61..=0x7A => b as char,
            0xC1..=0xDA => (b - 0x60) as char,
            _ => '?',
        };
        values(name).map(letter).collect()
    };
    let allowed = |c: char| match c {
        '/' | '?' => '_',
        '\\' | ':' | '*' | '"' | '<' | '>' | '|' if cfg!(windows) => '_',
        _ => c,
    };
    shown.chars().map(allowed).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_byte_survives() {
        let all: Vec<u8> = (0..=255).collect();
        for b in all.chunks(MAX) {
            assert_eq!(bytes(&text(b)).unwrap(), b);
        }
    }

    /// Characters are the same wherever a C64 has them twice.
    #[test]
    fn glyphs() {
        for n in 0..32 {
            assert_eq!(glyph(0x60 + n), glyph(0xC0 + n));
            assert_eq!(glyph(n), (glyph(0x40 + n).0, true));
            assert_eq!(glyph(0x80 + n), (glyph(0xC0 + n).0, true));
            if n < 31 {
                assert_eq!(glyph(0xA0 + n), glyph(0xE0 + n));
            }
        }
        assert_eq!(glyph(0xFF), glyph(0xDE));
        assert_eq!(display(&text(b"A/B \xD3^_\\\x01")), "A/B ♥↑←£A");
        // Every other character is different.
        let shown: std::collections::BTreeSet<char> = (0x20..=0x5F).chain(0xA0..=0xDF).map(|b| glyph(b).0).collect();
        assert_eq!(shown.len(), 127);
    }

    #[test]
    fn typed_names() {
        assert_eq!(new("Readme.txt").unwrap(), "README.TXT");
        assert_eq!(bytes(&new("a_b^").unwrap()).unwrap(), b"A\x5FB\x5E");
        let e = |n: &str| new(n).unwrap_err().to_string();
        assert_eq!(e("CAFÉ"), "names can't contain É");
        assert_eq!(e("A VERY LONG FILE NAME"), "names can be a maximum of 16 characters");
        assert_eq!(e("A,B"), "names can't contain , * ? = or :");
        assert_eq!(e(""), "a name can't be empty");
        // What is displayed can be typed.
        for b in (0x20..=0x5F).chain(0xA1..=0xDF).filter(|&b| !RESERVED.contains(&(b as char))) {
            assert_eq!(new(&display(&text(&[b]))).unwrap(), text(&[b]), "{b:02X}");
        }
    }

    #[test]
    fn finding_a_name() {
        let names: Vec<String> = [&b"\x02OOT"[..], b"BOOT", b"HI\xD3", b"HI\x73"].iter().map(|n| text(n)).collect();
        let find = |typed: &str| find(names.iter(), typed).map(|n| bytes(n).unwrap());
        assert_eq!(find("boot").unwrap(), b"BOOT");
        assert_eq!(find("hi♥").unwrap(), b"HI\xD3");
        assert_eq!(find("BOO"), None);
        assert!(is_typed("GAMES ♥", "games ♥") && !is_typed("GAMES", "GAMES 2"));
    }

    #[test]
    fn padding() {
        assert_eq!(padded(b"AB")[..4], [b'A', b'B', PAD, PAD]);
        assert_eq!(unpadded(b"AB\xA0,8,1\xA0"), b"AB");
        assert_eq!(unpadded(&[b'X'; 16]), [b'X'; 16]);
        assert_eq!(unpadded(&[PAD; 16]), [PAD]);
    }

    #[test]
    fn pc_names() {
        assert_eq!(pc(&text(b"A/B\x01^_\\"), false), "A_B_^_£");
        assert_eq!(pc(&text(b"\xC8ELLO"), false), "hELLO");
        assert_eq!(pc("photo manager", true), "photo manager");
    }
}

//! A directory as a C64 displays it with `LOAD "$",8` and `LIST`.
//!
//! The drive sends its directory as a BASIC program with a line for each file,
//! and LIST displays that program. `program` makes the one the drive's DOS does
//! and `list` displays it as LIST does. Both were checked against the program and
//! the screen of a C64 in VICE. A line longer than the C64's screen isn't split.

use super::{PAD, names};

/// A file's entry, as much of it as its line has.
pub struct Line {
    /// The type with its bits for a closed and a locked file.
    pub file_type: u8,
    pub name: [u8; names::MAX],
    pub blocks: u16,
}

/// The types a directory displays, by their value. A 1581 has six and the other
/// drives five. For any other value DOS sends what comes after its table.
pub type Types = [&'static [u8; 3]; 8];
pub static TYPES_1541: Types = [b"DEL", b"SEQ", b"PRG", b"USR", b"REL", b"EL\x08", b"EQ\0", b"RG\0"];
pub static TYPES_1581: Types = [b"DEL", b"SEQ", b"PRG", b"USR", b"REL", b"CBM", b"EL\0", b"EQ?"];
/// Also a 2040's, 8250's and hard disk's.
pub static TYPES_8050: Types = [b"DEL", b"SEQ", b"PRG", b"USR", b"REL", b"EL\0", b"EQ?", b"RG\x7F"];

const QUOTE: u8 = b'"';
const REVERSE_ON: u8 = 0x12;
const REVERSE_OFF: u8 = 0x92;
const DELETE: u8 = 0x14;
const RETURN: u8 = 0x0D;
const SHIFT_RETURN: u8 = 0x8D;

/// Characters in a line's text.
const FILE_TEXT: usize = 27;
const FREE_TEXT: usize = 25;

/// The place of a line in memory, which `LOAD` corrects. Only 0 has a meaning.
const LINK: [u8; 2] = [1, 1];

/// Offsets in a title of the ID and DOS version.
const LABEL: std::ops::Range<usize> = 18..23;

/// Bytes of a disk's header from its name to its DOS version.
pub const TITLE: usize = LABEL.end;

fn space(b: u8) -> u8 {
    if b == PAD { b' ' } else { b }
}

/// The program a drive sends for a directory.
pub fn program(title: &[u8; TITLE], files: &[Line], free: u16, types: &Types) -> Vec<u8> {
    let mut p = Vec::new();
    let mut line = |number: u16, text: &[u8]| {
        p.extend(LINK);
        p.extend(number.to_le_bytes());
        p.extend(text);
        p.push(0);
    };
    let mut text = vec![REVERSE_ON, QUOTE];
    text.extend(title[..names::MAX].iter().map(|&b| space(b)));
    text.extend([QUOTE, b' ']);
    text.extend(title[LABEL].iter().map(|&b| space(b)));
    // A disk without a DOS version has 1.
    if title[TITLE - 1] == PAD {
        text.pop();
        text.push(b'1');
    }
    line(0, &text);
    for f in files {
        let before = match f.blocks {
            0..=9 => 3,
            10..=99 => 2,
            _ => 1,
        };
        let mut text = vec![b' '; before];
        text.push(QUOTE);
        // The name ends at a PAD or a quote. What follows is displayed after it.
        let end = f.name.iter().position(|&b| b == PAD || b == QUOTE).unwrap_or(names::MAX);
        text.extend(&f.name[..end]);
        text.push(QUOTE);
        text.extend(f.name.iter().skip(end + 1).map(|b| b & 0x7F));
        text.resize(before + names::MAX + 2, b' ');
        text.push(if f.file_type & 0x80 == 0 { b'*' } else { b' ' });
        text.extend(types[f.file_type as usize & 7]);
        text.push(if f.file_type & 0x40 != 0 { b'<' } else { b' ' });
        text.resize(FILE_TEXT, b' ');
        line(f.blocks, &text);
    }
    let mut text = b"BLOCKS FREE.".to_vec();
    text.resize(FREE_TEXT, b' ');
    line(free, &text);
    p.extend([0, 0]);
    p
}

/// The words LIST displays for the values from $80 outside quotes.
const KEYWORDS: [&str; 76] = [
    "END", "FOR", "NEXT", "DATA", "INPUT#", "INPUT", "DIM", "READ", "LET", "GOTO", "RUN", "IF", "RESTORE", "GOSUB", "RETURN",
    "REM", "STOP", "ON", "WAIT", "LOAD", "SAVE", "VERIFY", "DEF", "POKE", "PRINT#", "PRINT", "CONT", "LIST", "CLR", "CMD",
    "SYS", "OPEN", "CLOSE", "GET", "NEW", "TAB(", "TO", "FN", "SPC(", "THEN", "NOT", "STEP", "+", "-", "*", "/", "^", "AND",
    "OR", ">", "=", "<", "SGN", "INT", "ABS", "USR", "FRE", "POS", "SQR", "RND", "LOG", "EXP", "COS", "SIN", "TAN", "ATN",
    "PEEK", "LEN", "STR$", "VAL", "ASC", "CHR$", "LEFT$", "RIGHT$", "MID$", "GO",
];

/// A character on the screen and whether it is reversed.
pub type Cell = (char, bool);

/// The C64's screen, as far as a listing uses it.
#[derive(Default)]
struct Screen {
    lines: Vec<Vec<Cell>>,
    /// Control codes are displayed, not obeyed, after a quote.
    quote: bool,
    reverse: bool,
}

impl Screen {
    fn new_line(&mut self) {
        self.lines.push(Vec::new());
        self.quote = false;
        self.reverse = false;
    }

    fn print(&mut self, b: u8) {
        let line = self.lines.last_mut().expect("a line to print on");
        let (c, control) = names::glyph(b);
        match b {
            RETURN | SHIFT_RETURN => self.new_line(),
            DELETE => {
                line.pop();
            }
            _ if !control || self.quote => line.push((c, self.reverse || control)),
            REVERSE_ON => self.reverse = true,
            REVERSE_OFF => self.reverse = false,
            // Colours, and codes that move the cursor.
            _ => {}
        }
        if b == QUOTE {
            self.quote = !self.quote;
        }
    }
}

/// The lines LIST displays for a program.
pub fn list(program: &[u8]) -> Vec<Vec<Cell>> {
    let mut screen = Screen::default();
    let mut rest = program;
    // A link whose second byte is 0 is the end.
    while let [_, 1..=0xFF, lo, hi, text @ ..] = rest {
        let end = text.iter().position(|&b| b == 0).unwrap_or(text.len());
        rest = text.get(end + 1..).unwrap_or(&[]);
        screen.new_line();
        let number = u16::from_le_bytes([*lo, *hi]).to_string();
        number.bytes().chain(*b" ").for_each(|b| screen.print(b));
        // LIST has its own record of quotes, which a return doesn't end.
        let mut quoted = false;
        for &b in &text[..end] {
            quoted ^= b == QUOTE;
            match KEYWORDS.get((b as usize).wrapping_sub(0x80)) {
                Some(word) if !quoted => word.bytes().for_each(|b| screen.print(b)),
                None if !quoted && (0x80..0xFF).contains(&b) => {}
                _ => screen.print(b),
            }
        }
    }
    for line in &mut screen.lines {
        let end = line.iter().rposition(|&c| c != (' ', false)).map_or(0, |n| n + 1);
        line.truncate(end);
    }
    screen.lines
}

/// A line for a terminal, with the codes that reverse its characters.
pub fn styled(line: &[Cell]) -> String {
    let mut s = String::new();
    let mut reversed = false;
    for &(c, r) in line.iter().chain([&('\0', false)]) {
        if r != reversed {
            s += if r { "\x1b[7m" } else { "\x1b[0m" };
            reversed = r;
        }
        if c != '\0' {
            s.push(c);
        }
    }
    s
}

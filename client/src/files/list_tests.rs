//! `ls` against what each machine displays of the same disk: LIST on a C64 in
//! VICE, and List on Workbench 3.1 in MAME. test/vice.py and test/workbench.py
//! capture those.

use super::*;
use crate::fs::cbm::listing::{Line, TITLE, TYPES_1541, TYPES_1581, TYPES_8050, list, program, styled};
use crate::backend::FileBackend;
use crate::fs::ffs;
use crate::fs::ffs::tests::{bytes, image, set_date, unsynced};
use chrono::{NaiveDate, NaiveDateTime, TimeDelta};

/// The date the Amiga was set to for the capture, a Thursday.
fn now() -> NaiveDateTime {
    NaiveDate::from_ymd_opt(2026, 12, 24).unwrap().and_hms_opt(12, 0, 0).unwrap()
}

fn amiga(date: NaiveDateTime, protection: u32, comment: &str) -> Attributes {
    Attributes::Amiga(ffs::Attributes { protection, own: protection, date: DateStamp::from_local(date), comment: comment.into() })
}

/// Makes the disks that test/workbench.py has an Amiga list: a floppy disk with a
/// file for each thing List displays, an empty one, one with OFS, and a hard disk
/// with larger files.
fn amiga_disks() -> [PathBuf; 4] {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp");
    std::fs::create_dir_all(&dir).unwrap();
    let floppy = |file: &str, name: &'static str, fs| {
        let path = dir.join(file);
        let _ = std::fs::remove_file(&path);
        let layout = crate::layout::amiga::dd();
        let options = crate::volume::Options { name: Some(name), fs: Some(fs), ..Default::default() };
        assert!(crate::floppy::create_image(&path, &layout, options, true).unwrap());
        path
    };
    let listed = floppy("list-files.adf", "Listing", ffs::FFS_INTL);
    let mut s = Session::open(Arc::new(Disk::new(Box::new(FileBackend::open(&listed).unwrap())))).unwrap();
    let fs = s.fs(0).unwrap();
    let noon = now();
    let mut file = |path: &[&str], size: usize, a: Attributes| {
        fs.create(path, size as u64, &mut bytes(size, 1).as_slice(), &a).unwrap();
    };
    let old = NaiveDate::from_ymd_opt(1994, 7, 6).unwrap().and_hms_opt(12, 39, 13).unwrap();
    // Its block is used again later, by a file that is last by name and by age.
    file(&["Gone"], 5, amiga(old, 0, ""));
    for (name, size) in [("empty", 0), ("one", 1), ("Block", 512), ("Blocks", 40_000), ("large", 300_000)] {
        file(&[name], size, amiga(old, 0, ""));
    }
    file(&["Name of 30 characters, or more"], 5, amiga(old, 0, ""));
    file(&["Name of 24 characters..."], 5, amiga(old, 0, ""));
    file(&["Name of 25 characters...."], 5, amiga(old, 0, ""));
    file(&["All bits"], 5, amiga(old, 0xF0, ""));
    file(&["No bits"], 5, amiga(old, 0x0F, ""));
    file(&["Read only"], 5, amiga(old, 0x05, ""));
    file(&["Comment"], 5, amiga(old, 0, "A comment"));
    file(&["Long comment"], 5, amiga(old, 0, &"0123456789".repeat(8)[..79]));
    file(&["\u{C4}pfel"], 5, amiga(old, 0, "\u{FC}ber"));
    for days in -2..=9 {
        let date = noon - TimeDelta::days(days) - TimeDelta::seconds(3 * 3600 + 297);
        file(&[&format!("Days {days}")], 5, amiga(date, 0, ""));
    }
    file(&["Later today"], 5, amiga(noon + TimeDelta::hours(9), 0, ""));
    for (name, y, m, d) in [("Epoch", 1978, 1, 1), ("Y99", 1999, 12, 31), ("Y00", 2000, 1, 1), ("Y45", 2045, 12, 31), ("Y78", 2078, 1, 1), ("Y80", 2080, 6, 15)] {
        file(&[name], 5, amiga(NaiveDate::from_ymd_opt(y, m, d).unwrap().and_hms_opt(0, 0, 0).unwrap(), 0, ""));
    }
    for path in [&["Dir"][..], &["Dir", "Sub"], &["Dir", "Only"], &["Empty dir"]] {
        fs.mkdir(path, &amiga(old, 0, if path.len() == 1 { "A directory" } else { "" })).unwrap();
    }
    for name in ["Dir/inside", "Dir/Only/file"] {
        let path: Vec<&str> = name.split('/').collect();
        fs.create(&path, 5, &mut &b"12345"[..], &amiga(old, 0, "")).unwrap();
    }

    fs.delete(&["Gone"]).unwrap();
    fs.create(&["zz Last"], 5, &mut &b"12345"[..], &amiga(old, 0, "")).unwrap();
    drop(s);
    // What is created in a directory changes its date.
    for path in [&["Dir"][..], &["Dir", "Only"]] {
        set_date(&listed, path, DateStamp::from_local(old));
    }

    let ofs = floppy("list-ofs.adf", "Old", ffs::OFS);
    let mut s = Session::open(Arc::new(Disk::new(Box::new(FileBackend::open(&ofs).unwrap())))).unwrap();
    for size in [0, 1, 487, 488, 489, 512, 976, 1024, 40_000, 200_000] {
        let data = bytes(size, 1);
        s.fs(0).unwrap().create(&[&size.to_string()], size as u64, &mut data.as_slice(), &amiga(old, 0, "")).unwrap();
    }

    let empty = floppy("list-empty.adf", "Nothing", ffs::FFS_INTL);
    let hard = image("list-hard.hdf", 24, 3);
    let mut s = Session::open(Arc::new(Disk::new(unsynced(&hard)))).unwrap();
    let fs = s.fs(0).unwrap();
    for (name, size) in [("Million", 1_234_567), ("Ten million", 12_345_678)] {
        fs.create(&[name], size, &mut io::repeat(7), &amiga(old, 0, "")).unwrap();
    }
    [listed, empty, ofs, hard]
}

/// The lines `ls` displays for `typed`.
fn ls(s: &mut Session, typed: &str) -> Vec<String> {
    let l = if typed.is_empty() { s.cwd.clone().unwrap() } else { s.resolve(typed).unwrap() };
    s.listing(&l, typed, now().date()).unwrap()
}

#[test]
fn lists_a_disk_as_an_amiga_does() {
    let [listed, empty, ofs, hard] = amiga_disks();
    let open = |path: &PathBuf| {
        let backend = Box::new(FileBackend::open(path).unwrap());
        Session::open(Arc::new(Disk::new(backend))).unwrap()
    };
    // Each drive on the Amiga is DF0 here.
    let check = |s: &mut Session, typed: &str, drive: &str, captured: &str| {
        let want: Vec<String> = captured.lines().map(|l| l.replace(drive, "DF0:")).collect();
        assert_eq!(ls(s, typed), want, "{typed}");
    };
    let mut s = open(&listed);
    check(&mut s, "DF0:", "DF1:", include_str!("testdata/amiga-volume.txt"));
    check(&mut s, "DF0:Dir", "DF1:", include_str!("testdata/amiga-directory.txt"));
    check(&mut s, "DF0:Empty dir", "DF1:", include_str!("testdata/amiga-empty-directory.txt"));
    check(&mut s, "DF0:Comment", "DF1:", include_str!("testdata/amiga-file.txt"));
    check(&mut s, "DF0:dir/INSIDE", "DF1:", include_str!("testdata/amiga-file-in-directory.txt"));
    let mut dirs = s.fs(0).unwrap().list(&["Dir"]).unwrap();
    dirs.retain(|e| e.kind == Kind::Dir);
    let want: Vec<&str> = include_str!("testdata/amiga-only-directories.txt").lines().collect();
    assert_eq!(ffs::list::list("DF1:Dir", &dirs, now().date()), want);
    s.cd(Some("DF0:Dir")).unwrap();
    check(&mut s, "", "DF1:", include_str!("testdata/amiga-no-path.txt"));
    check(&mut s, "Only", "DF1:", include_str!("testdata/amiga-current-directory.txt"));
    check(&mut s, "INSIDE", "DF1:", include_str!("testdata/amiga-current-directory-file.txt"));
    check(&mut open(&empty), "DF0:", "DF2:", include_str!("testdata/amiga-empty.txt"));
    check(&mut open(&ofs), "DF0:", "DF3:", include_str!("testdata/amiga-ofs.txt"));
    check(&mut open(&hard), "DH0:", "none", include_str!("testdata/amiga-hard.txt"));
}

/// List displays a link with its own name and what it links to.
#[test]
fn lists_links_as_an_amiga_does() {
    let old = NaiveDate::from_ymd_opt(1994, 7, 6).unwrap().and_hms_opt(12, 39, 13).unwrap();
    let link = |name: &str, dir, size, protection| Entry {
        name: name.into(),
        kind: Kind::HardLink { dir },
        size,
        attributes: amiga(old, protection, ""),
    };
    let links =
        [link("a file", false, 40_000, 0), link("a directory", true, 0, 0), link("protected", false, 5, 0x0F), link("commented", false, 5, 0)];
    let want: Vec<&str> = include_str!("testdata/amiga-links.txt").lines().collect();
    assert_eq!(ffs::list::list("", &links, now().date()), want);
}

/// A listing on a C64: the disk, the program the drive sent and the screen.
macro_rules! listing {
    ($name:literal, $disk:literal) => {
        (
            $name,
            include_str!(concat!("testdata/disk-", $disk, ".txt")),
            include_str!(concat!("testdata/program-", $name, ".txt")),
            include_str!(concat!("testdata/list-", $name, ".txt")),
        )
    };
}

const C64: [(&str, &str, &str, &str); 14] = [
    listing!("files", "files"),
    listing!("names", "names"),
    listing!("low", "low"),
    listing!("high", "high"),
    listing!("breaks", "breaks"),
    listing!("1581", "1581"),
    listing!("empty", "empty"),
    listing!("types-1541", "types-1541"),
    listing!("types-1571", "types-1571"),
    listing!("types-1581", "types-1581"),
    listing!("one-file", "files"),
    listing!("pattern", "files"),
    listing!("pattern-one-character", "files"),
    listing!("no-match", "files"),
];

fn unhex(hex: &str) -> Vec<u8> {
    let digits = hex.trim_end().as_bytes();
    digits.chunks(2).map(|h| u8::from_str_radix(std::str::from_utf8(h).unwrap(), 16).unwrap()).collect()
}

/// The characters the C64's character ROM has for the first 128 screen codes, in
/// Unicode's versions. It is the published table for the screen, not the one for
/// names that the client uses.
fn screen_character(code: u8) -> char {
    const GRAPHICS: &str = "─♠🭲🭸🭷🭶🭺🭱🭴╮╰╯🭼╲╱🭽🭾●🭻♥🭰╭╳○♣🭵♦┼🮌│π◥ ▌▄▔▁▏▒▕🮏◤🮇├▗└┐▂┌┴┬┤▎▍🮈🮂🮃▃🭿▖▝┘▘▚";
    match code {
        0x00..=0x1B => (code + 0x40) as char,
        0x1C => '£',
        0x1D => ']',
        0x1E => '↑',
        0x1F => '←',
        0x20..=0x3F => code as char,
        _ => GRAPHICS.chars().nth(code as usize - 0x40).unwrap(),
    }
}

/// The lines of a listing on a C64's screen.
fn screen(text: &str) -> Vec<String> {
    let rows: Vec<Vec<u8>> = text.lines().map(unhex).collect();
    let trimmed = |r: &Vec<u8>| r.len() - r.iter().rev().take_while(|&&b| b == b' ').count();
    // The word LIST, then the listing after an empty line, then READY.
    let list = rows.iter().position(|r| r.starts_with(b"\x0C\x09\x13\x14 ")).map_or(0, |n| n + 2);
    let ready = rows.iter().rposition(|r| r.starts_with(b"\x12\x05\x01\x04\x19.")).unwrap();
    let mut lines = Vec::new();
    for row in &rows[list..ready] {
        let cells: Vec<_> = row[..trimmed(row)].iter().map(|&c| (screen_character(c & 0x7F), c & 0x80 != 0)).collect();
        lines.push(styled(&cells));
    }
    lines
}

/// The drive's program with the places LOAD puts in it, up to `length`.
fn loaded(program: &[u8], length: usize) -> Vec<u8> {
    let mut p = program.to_vec();
    let mut at = 0;
    while p[at + 1] != 0 {
        let end = at + 4 + p[at + 4..].iter().position(|&b| b == 0).unwrap() + 1;
        p[at..at + 2].copy_from_slice(&(0x0801 + end as u16).to_le_bytes());
        at = end;
    }
    p.truncate(length);
    p
}

#[test]
fn lists_a_disk_as_a_c64_does() {
    for (name, disk, sent, displayed) in C64 {
        let is_1581 = name.ends_with("1581");
        let mut image = vec![0; 819_200];
        for line in disk.lines() {
            let (n, hex) = line.split_once(' ').unwrap();
            let data = unhex(hex);
            image[n.parse::<usize>().unwrap() * 256..][..data.len()].copy_from_slice(&data);
        }
        image.truncate(if is_1581 { 819_200 } else { 349_696 });
        let (track, title) = if is_1581 { (39 * 40, 4) } else { (357, 0x90) };
        let title: &[u8; TITLE] = image[track * 256 + title..][..TITLE].try_into().unwrap();
        let mut at = track + if is_1581 { 3 } else { 1 };
        let mut files = Vec::new();
        loop {
            let sector = &image[at * 256..][..256];
            files.extend(sector.chunks(32).filter(|e| e[2] != 0).map(|e| Line {
                file_type: e[2],
                name: e[5..21].try_into().unwrap(),
                blocks: u16::from_le_bytes([e[30], e[31]]),
            }));
            if sector[0] == 0 {
                break;
            }
            at = track + sector[1] as usize;
        }
        match name {
            "one-file" => files.retain(|f| f.name.starts_with(b"LEVELS")),
            "pattern" | "pattern-one-character" => files.retain(|f| f.name.starts_with(b"BO")),
            "no-match" => files.clear(),
            _ => {}
        }
        let sent = unhex(sent);
        let free = match name {
            "empty" | "types-1571" => 1328,
            _ if is_1581 => 3160,
            _ => 664,
        };
        let types = if is_1581 { &TYPES_1581 } else { &TYPES_1541 };
        let made = program(title, &files, free, types);
        assert_eq!(loaded(&made, sent.len()), sent, "{name}");
        let lines: Vec<String> = list(&made).iter().map(|l| styled(l)).collect();
        assert_eq!(lines, screen(displayed), "{name}");
    }
}

/// The programs an 8050 and a D9090 sent a PET in VICE for the files of the listing
/// "files" and a file of each type DOS doesn't have.
#[test]
fn an_ieee_488_drives_program() {
    let files = [
        ("BOOT", 0x82, 1), ("HIGH SCORES", 0x81, 10), ("LEVELS", 0x84, 100), ("SIXTEEN LETTERS!", 0x83, 664), ("LOCKED", 0xC2, 35),
        ("UNFINISHED", 0x02, 0), ("BOTH", 0x42, 12), ("DELETED", 0x80, 0), ("TRAILING ", 0x82, 5), (" LEADING", 0x82, 5),
        ("FIVE", 0x85, 3), ("SIX", 0xC6, 3), ("SEVEN", 0x87, 3),
    ];
    let files = files.map(|(name, file_type, blocks)| {
        let mut padded = [0xA0; 16];
        padded[..name.len()].copy_from_slice(name.as_bytes());
        Line { file_type, name: padded, blocks }
    });
    for (sent, dos, free) in [
        (include_str!("testdata/program-8050.txt"), b"2C", 2052),
        (include_str!("testdata/program-D9090.txt"), b"3A", 29_162),
    ] {
        let mut title = [0xA0; TITLE];
        title[..9].copy_from_slice(b"FULL NAME");
        title[18..20].copy_from_slice(b"ID");
        title[21..23].copy_from_slice(dos);
        assert_eq!(program(&title, &files, free, &TYPES_8050), unhex(sent.trim()));
    }
}

/// `ls` of entire disks and of a 1581's partition.
#[test]
fn ls_is_the_listing_of_a_c64() {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp");
    std::fs::create_dir_all(&dir).unwrap();
    let real = include_str!("../fs/cbm/testdata/real-1581.txt");
    for (typed, extension, size, disk, displayed) in [
        ("8:", "d64", 174_848, include_str!("testdata/disk-files.txt"), include_str!("testdata/list-files.txt")),
        ("8:levels", "d64", 174_848, include_str!("testdata/disk-files.txt"), include_str!("testdata/list-one-file.txt")),
        ("8:", "d64", 174_848, include_str!("testdata/disk-names.txt"), include_str!("testdata/list-names.txt")),
        ("8:", "d71", 349_696, include_str!("testdata/disk-empty.txt"), include_str!("testdata/list-empty.txt")),
        ("8:", "d81", 819_200, include_str!("testdata/disk-1581.txt"), include_str!("testdata/list-1581.txt")),
        ("8:data", "d81", 819_200, real, include_str!("testdata/list-partition.txt")),
    ] {
        let mut image = vec![0; size];
        for line in disk.lines() {
            let (n, hex) = line.split_once(' ').unwrap();
            let data = unhex(hex);
            image[n.parse::<usize>().unwrap() * 256..][..data.len()].copy_from_slice(&data);
        }
        let path = dir.join(format!("ls-c64.{extension}"));
        std::fs::write(&path, image).unwrap();
        let mut s = Session::open(Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())))).unwrap();
        assert_eq!(ls(&mut s, typed), screen(displayed), "{typed} {extension}");
    }
}

//! The file commands on Commodore disks: D64 and D81 files, and a drive of the
//! simulator.

use super::tests::{Line, pc_dir, run};
use super::*;
use crate::backend::FileBackend;
use crate::fs::cbm::{Attributes, FileType, names, pc64};
use crate::fs::ffs::tests::bytes;
use crate::volume::Options;
use clap::Parser;
use std::collections::BTreeMap;

const RECORDS: &[u8] = include_bytes!("../fs/cbm/testdata/records.cvt");

/// An empty disk in an image file, of the kind its extension is for.
fn image(dir: &Path, name: &str) -> PathBuf {
    let path = dir.join(name);
    let layout = crate::image::for_file(&path).unwrap().only_layout().unwrap();
    let options = Options { name: Some("Test Disk"), id: Some("TD"), ..Options::default() };
    assert!(crate::floppy::create_image(&path, &layout, options, true).unwrap());
    path
}

fn session(path: &Path) -> Session {
    Session::open(Arc::new(Disk::new(Box::new(FileBackend::open(path).unwrap())))).unwrap()
}

/// The files `ls` displays, without the title and the free blocks.
fn listing(s: &mut Session, dir: &str) -> Vec<String> {
    let l = s.resolve(dir).unwrap();
    let mut lines = s.listing(&l, dir, Default::default()).unwrap();
    lines.pop();
    lines.split_off(1)
}

fn pc_files(dir: &Path) -> BTreeMap<String, Vec<u8>> {
    let files = std::fs::read_dir(dir).unwrap().map(|f| f.unwrap().path());
    files.map(|p| (p.file_name().unwrap().to_string_lossy().into_owned(), std::fs::read(&p).unwrap())).collect()
}

fn pc64_file(name: &[u8], record_length: u8, data: &[u8]) -> Vec<u8> {
    [&pc64::header(name, record_length), data].concat()
}

#[test]
fn a_disk_goes_to_the_pc_and_back() {
    let dir = pc_dir("cbm-both-ways");
    let from = dir.join("from");
    std::fs::create_dir(&from).unwrap();
    let mut want = BTreeMap::new();
    let mut add = |name: &str, data: Vec<u8>| {
        std::fs::write(from.join(name), &data).unwrap();
        want.insert(name.to_string(), data);
    };
    add("BOOT.prg", bytes(1000, 1));
    add("SCORES.seq", bytes(254, 2));
    add("DATA.usr", bytes(1, 3));
    add("A.B.seq", bytes(300, 4));
    add("NAME.PRG.seq", bytes(5, 5));
    // Names a PC file can't have, two of them the same on the PC.
    add("A_B.p00", pc64_file(b"A/B", 0, &bytes(600, 6)));
    add("A_B.p01", pc64_file(b"A\x01B", 0, &bytes(700, 7)));
    add("lower.s00", pc64_file(b"\xCC\xCF\xD7\xC5\xD2", 0, &bytes(10, 8)));
    add("LEVELS.r00", pc64_file(b"LEVELS", 100, &bytes(1200, 9)));
    let geos = [&RECORDS[..28], &[8], &RECORDS[29..]].concat();
    add("Records Test.cvt", geos);

    for disk in ["both.d64", "both.d81"] {
        let mut s = session(&image(&dir, disk));
        run(&mut s, &format!("put -r {} 8:", from.display())).unwrap();
        let to = dir.join(format!("{disk}-out"));
        run(&mut s, &format!("get -r 8: {}", to.display())).unwrap();
        let got = pc_files(&to);
        // The first of the two in the disk's order is .p00.
        assert_eq!(got.keys().collect::<Vec<_>>(), want.keys().collect::<Vec<_>>());
        for (name, data) in &want {
            assert!(got[name] == *data, "{disk} {name}");
        }
        // The same files again are replaced, not numbered.
        run(&mut s, &format!("put -r --yes {} 8:", to.display())).unwrap();
        for _ in 0..2 {
            run(&mut s, &format!("get -r --yes 8: {}", to.display())).unwrap();
            assert_eq!(pc_files(&to.join("TEST DISK")), got);
        }
        assert_eq!(listing(&mut s, "8:").len(), want.len());
    }
}

/// Each of a file's 100 PC64 names is another file's.
#[test]
fn every_pc64_name_exists() {
    let dir = pc_dir("cbm-hundred");
    let mut s = session(&image(&dir, "hundred.d64"));
    for (file, extension) in [("a.p00", "p"), ("b.s00", "s")] {
        std::fs::write(dir.join(file), pc64_file(b"A/B", 0, b"x")).unwrap();
        run(&mut s, &format!("put --yes {} 8:", dir.join(file).display())).unwrap();
        for n in 0..100 {
            std::fs::write(dir.join(format!("A_B.{extension}{n:02}")), b"").unwrap();
        }
        let path = dir.join("A_B");
        let path = path.display();
        let want = format!("{path}.{extension}00 to {path}.{extension}99: files already exist\nUse a different PC directory");
        assert_eq!(run(&mut s, &format!("get 8:a/b {}", dir.display())).unwrap_err(), want);
    }
}

#[test]
fn listings() {
    let dir = pc_dir("cbm-ls");
    let mut s = session(&image(&dir, "ls.d81"));
    let f = dir.join("Readme.txt");
    std::fs::write(&f, bytes(2500, 1)).unwrap();
    std::fs::write(dir.join("records.cvt"), RECORDS).unwrap();
    run(&mut s, &format!("put {} 8:", f.display())).unwrap();
    run(&mut s, &format!("put --file-type seq {} 8:z♥", f.display())).unwrap();
    run(&mut s, &format!("put {} 8:", dir.join("records.cvt").display())).unwrap();
    run(&mut s, "mkdir --blocks 400 8:Data").unwrap();
    let mut lines = |typed: &str| {
        let l = s.resolve(typed).unwrap();
        s.listing(&l, typed, Default::default()).unwrap()
    };
    let title = "0 \x1b[7m\"TEST DISK       \" TD 3D\x1b[0m";
    let geos = format!("8    \"{}\"     USR", names::display("Records Test"));
    let free = "2732 BLOCKS FREE.";
    let files = ["10   \"README.TXT\"       PRG", "10   \"Z♥\"               SEQ", &geos, "400  \"DATA\"             CBM"];
    assert_eq!(lines("8:"), [&[title], &files[..], &[free]].concat());
    assert_eq!(lines("8:z♥"), [title, files[1], free]);
    assert_eq!(lines("8:records test"), [title, files[2], free]);
    assert_eq!(lines("8:data"), ["0 \x1b[7m\"DATA            \" TD 3D\x1b[0m", "360 BLOCKS FREE."]);
    run(&mut s, "ls").unwrap();
    run(&mut s, "ls 8:data").unwrap();
    run(&mut s, "info --free").unwrap();
    assert_eq!(s.fs(0).unwrap().volume().unwrap().name, "TEST DISK");
}

#[test]
fn names_and_types() {
    let dir = pc_dir("cbm-names");
    let mut s = session(&image(&dir, "names.d64"));
    let f = dir.join("boot.PRG");
    std::fs::write(&f, b"boot").unwrap();
    let put = format!("put {}", f.display());
    run(&mut s, &format!("{put} 8:")).unwrap();
    run(&mut s, &format!("{put} 8:a/b")).unwrap();
    run(&mut s, &format!("{put} 8:other.prg")).unwrap();
    run(&mut s, "cp 8:boot 8:copy").unwrap();
    run(&mut s, "mv 8:other.prg 8:moved").unwrap();
    let names: Vec<String> = s.fs(0).unwrap().list(&[]).unwrap().into_iter().map(|e| e.name).collect();
    assert_eq!(names, ["BOOT", "A/B", "MOVED", "COPY"]);
    // By the disk's name, regardless of case.
    let l = s.resolve("test disk:Boot").unwrap();
    assert_eq!((l.path[0].as_str(), s.display(&l)), ("BOOT", "test disk:Boot".to_string()));

    let get = |s: &mut Session, line: &str| run(s, &line.replace("DIR", &dir.display().to_string()));
    get(&mut s, "get 8:a/b DIR").unwrap();
    assert_eq!(std::fs::read(dir.join("A_B.p00")).unwrap(), pc64_file(b"A/B", 0, b"boot"));
    get(&mut s, "get 8:boot DIR/x.bin").unwrap();
    assert_eq!(std::fs::read(dir.join("x.bin")).unwrap(), b"boot");
    get(&mut s, "get 8:boot DIR/x.p00").unwrap();
    assert_eq!(std::fs::read(dir.join("x.p00")).unwrap(), pc64_file(b"BOOT", 0, b"boot"));
    get(&mut s, "get --pc64 8:boot DIR").unwrap();
    assert_eq!(std::fs::read(dir.join("BOOT.p00")).unwrap(), pc64_file(b"BOOT", 0, b"boot"));
    get(&mut s, "put DIR/A_B.p00 8:named").unwrap();
    assert!(s.fs(0).unwrap().stat(&["NAMED"]).is_ok());

    let mut e = |line: &str| get(&mut s, line).unwrap_err().replace(&format!("{}/", dir.display()), "");
    assert_eq!(e("get 8:boot DIR/x.cvt"), "8:boot: not a GEOS file");
    assert_eq!(e("get 8:boot DIR/x.s00"), "8:boot: not a SEQ file");
    assert_eq!(e("get --pc64 8:boot DIR/x.r00"), "8:boot: not a REL file");
    assert_eq!(e("get --pc64 8:boot DIR/x.prg"), "8:boot: --pc64 requires an extension from .p00 to .p99");
    assert_eq!(e("get 8:nope DIR"), "8:nope: not found");
    assert_eq!(e("ls 8:a,b"), "8:a,b: names can't contain , * ? = or :");
    assert_eq!(e("ls 8:a,*"), "8:a,*: names can't contain , = or :");
    assert_eq!(e("mkdir 8:D"), "8: directories require a .d81 file");
    assert_eq!(e("ls boot"), "boot: path must start with a device or volume name, for example 8:");
    for (name, data, why) in [
        ("a.r00", &b"C64Fil"[..], "a.r00: not a PC64 file"),
        ("a.cvt", b"x", "a.cvt: not a Convert file"),
        ("levels.rel", b"x", "levels.rel: doesn't have a record length. Use a .r00 file"),
        ("CAFÉ", b"x", "8:CAFÉ: names can't contain É"),
        ("A VERY LONG FILE NAME", b"x", "8:A VERY LONG FILE NAME: names can be a maximum of 16 characters"),
    ] {
        std::fs::write(dir.join(name), data).unwrap();
        let args = PutArgs {
            own: Default::default(),
            recursive: false,
            yes: false,
            force: false,
            pc: dir.join(name),
            path: Some("8:".into()),
        };
        let got = s.run(&FileCommand::Put(args)).unwrap_err();
        assert_eq!(got.replace(&format!("{}/", dir.display()), ""), why);
    }
}

#[test]
fn locked_unclosed_and_other_files() {
    let dir = pc_dir("cbm-locked");
    let path = image(&dir, "locked.d64");
    let mut s = session(&path);
    let f = dir.join("f");
    std::fs::write(&f, b"new").unwrap();
    let mut locked = Attributes::new(FileType::Seq);
    locked.locked = true;
    let create = |s: &mut Session, name: &str, a: &Attributes| {
        s.fs(0).unwrap().create(&[name], 3, &mut &b"old"[..], &fs::Attributes::Cbm(a.clone())).unwrap();
    };
    create(&mut s, "LOCKED", &locked);
    create(&mut s, "OPEN", &Attributes::new(FileType::Prg));
    create(&mut s, "-----", &Attributes::new(FileType::Del));
    // The type of the second entry of track 18 sector 1, not closed.
    drop(s);
    let mut image = std::fs::read(&path).unwrap();
    image[0x16600 + 34] = 0x02;
    std::fs::write(&path, image).unwrap();
    let mut s = session(&path);

    assert_eq!(run(&mut s, "rm 8:locked").unwrap_err(), "8:locked: is locked. Use --force to delete it");
    let put = format!("put --yes {} 8:locked", f.display());
    assert_eq!(run(&mut s, &put).unwrap_err(), "8:locked: is locked. Use --force to replace it");
    run(&mut s, "cp 8:locked 8:copy").unwrap();
    assert_eq!(listing(&mut s, "8:")[3], "1    \"COPY\"             SEQ<");
    run(&mut s, &format!("{put} --force")).unwrap();
    assert_eq!(listing(&mut s, "8:")[0], "1    \"LOCKED\"           PRG");

    let get = |s: &mut Session, name: &str| run(s, &format!("get 8:{name} {}", dir.display()));
    assert_eq!(get(&mut s, "open").unwrap_err(), "8:open: is an unclosed file. Use validate to delete it");
    assert_eq!(run(&mut s, "type 8:open").unwrap_err(), "8:open: is an unclosed file. Use validate to delete it");
    assert_eq!(get(&mut s, "-----").unwrap_err(), "8:-----: is a DEL file");
    assert_eq!(run(&mut s, "cp 8:----- 8:x").unwrap_err(), "8:-----: is a DEL file");
    // Neither stops a copy of the entire disk.
    let out = dir.join("out");
    run(&mut s, &format!("get -r 8: {}", out.display())).unwrap();
    assert_eq!(pc_files(&out).into_keys().collect::<Vec<_>>(), ["COPY.seq", "LOCKED.prg"]);
    for line in ["rm 8:open", "rm --force 8:open"] {
        assert_eq!(run(&mut s, line).unwrap_err(), "8:open: is an unclosed file. Use validate to delete it");
    }
    run(&mut s, "rm --yes 8:o*").unwrap();
    assert_eq!(listing(&mut s, "8:").len(), 4);
    let free = s.fs(0).unwrap().free_blocks().unwrap();
    run(&mut s, "validate").unwrap();
    assert_eq!(names_of(&mut s, "8:"), ["LOCKED", "-----", "COPY"]);
    assert_eq!(s.fs(0).unwrap().free_blocks().unwrap(), free + 1);
}

#[test]
fn validate_reports_the_damaged_file() {
    let dir = pc_dir("cbm-validate");
    let path = image(&dir, "damaged.d81");
    let mut s = session(&path);
    let f = dir.join("notes");
    std::fs::write(&f, bytes(600, 1)).unwrap();
    run(&mut s, "mkdir --blocks 120 8:sub").unwrap();
    run(&mut s, &format!("put {} 8:sub", f.display())).unwrap();
    let mut b = std::fs::read(&path).unwrap();
    // The first file in the directory of tracks 78 to 80.
    let at = 77 * 40 * 256;
    assert_eq!((b[at + 3 * 256 + 2], b[at + 3 * 256 + 3]), (0x82, 79));
    b[at + 40 * 256] = 81;
    b[at + 40 * 256 + 1] = 2;
    std::fs::write(&path, &b).unwrap();
    let mut s = session(&path);
    assert_eq!(run(&mut s, "validate").unwrap_err(), "8:SUB/NOTES: the file is damaged at track 81 sector 2");
    s.cd(Some("8:sub")).unwrap();
    assert_eq!(run(&mut s, "validate").unwrap_err(), "8:SUB/NOTES: the file is damaged at track 81 sector 2");
    assert_eq!(std::fs::read(&path).unwrap(), b);
}

/// `put -r` checks for every directory before it copies a file.
#[test]
fn put_checks_for_directories_first() {
    let dir = pc_dir("cbm-put-dirs");
    let games = dir.join("games");
    std::fs::create_dir_all(games.join("sub/inner")).unwrap();
    for name in ["a.prg", "sub/b.prg", "sub/inner/c.prg", "z.prg"] {
        std::fs::write(games.join(name), bytes(300, 1)).unwrap();
    }
    let d = games.display();
    let put = format!("put -r {d} 8:");
    for disk in ["put.d64", "put.d71"] {
        let mut s = session(&image(&dir, disk));
        assert_eq!(run(&mut s, &put).unwrap_err(), format!("{d}/sub: directories require a .d81 file"));
        assert!(names_of(&mut s, "8:").is_empty(), "{disk}");
    }
    let mut s = session(&image(&dir, "put.d81"));
    assert_eq!(run(&mut s, &put).unwrap_err(), "8:sub: not found\nUse mkdir --blocks to create it");
    assert!(names_of(&mut s, "8:").is_empty());
    run(&mut s, "mkdir --blocks 240 8:sub").unwrap();
    assert_eq!(run(&mut s, &put).unwrap_err(), "8:sub/inner: not found\nUse mkdir --blocks to create it");
    assert_eq!(names_of(&mut s, "8:"), ["SUB"]);
    run(&mut s, "mkdir --blocks 120 8:sub/inner").unwrap();
    run(&mut s, &put).unwrap();
    assert_eq!(names_of(&mut s, "8:"), ["SUB", "A", "Z"]);
    assert_eq!(names_of(&mut s, "8:sub/inner"), ["C"]);
    // One without directories in it is copied.
    let mut s = session(&image(&dir, "flat.d64"));
    run(&mut s, &format!("put -r {d}/sub/inner 8:")).unwrap();
    assert_eq!(names_of(&mut s, "8:"), ["C"]);
}

/// Every command with `--image` accepts an image with 40 tracks.
#[test]
fn a_40_track_d64() {
    let dir = pc_dir("cbm-40");
    for errors in [false, true] {
        let path = image(&dir, if errors { "errors.d64" } else { "forty.d64" });
        let mut b = std::fs::read(&path).unwrap();
        assert_eq!(b.len(), 174_848);
        b.resize(196_608, 0);
        if errors {
            b.resize(197_376, 1);
        }
        let size = b.len();
        std::fs::write(&path, b).unwrap();
        let f = dir.join("notes.seq");
        std::fs::write(&f, "a").unwrap();
        let mut s = session(&path);
        run(&mut s, "info --free").unwrap();
        run(&mut s, &format!("put {} 8:", f.display())).unwrap();
        run(&mut s, "cp 8:notes 8:two").unwrap();
        run(&mut s, "mv 8:two 8:three").unwrap();
        run(&mut s, "type 8:three").unwrap();
        run(&mut s, &format!("get --yes 8:three {}", dir.display())).unwrap();
        run(&mut s, "rm 8:notes").unwrap();
        run(&mut s, "validate").unwrap();
        assert_eq!(names_of(&mut s, "8:"), ["THREE"]);
        assert_eq!(s.fs(0).unwrap().free_blocks().unwrap(), 663);
        let disk = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
        for quick in [true, false] {
            let options = Options { name: Some("Again"), ..Options::default() };
            assert!(crate::floppy::format(&disk, Some(&path), options, quick, true).unwrap());
            assert_eq!(session(&path).fs(0).unwrap().free_blocks().unwrap(), 664);
        }
        let b = std::fs::read(&path).unwrap();
        assert_eq!(b.len(), size);
        assert_eq!(b[0x16500 + 0xDD..0x16600], [0; 35], "the 1571's counts aren't on this disk");
    }
}

#[test]
fn directories_on_a_1581_disk() {
    let dir = pc_dir("cbm-dirs");
    let mut s = session(&image(&dir, "dirs.d81"));
    let f = dir.join("f.seq");
    std::fs::write(&f, bytes(900, 1)).unwrap();
    let e = |s: &mut Session, line: &str| run(s, line).unwrap_err();
    assert_eq!(e(&mut s, "mkdir 8:D"), "mkdir requires --blocks on a CBM DOS disk");
    for n in [0, 80, 130] {
        assert_eq!(e(&mut s, &format!("mkdir --blocks {n} 8:D")), "--blocks: must be a multiple of 40, minimum 120");
    }
    assert_eq!(e(&mut s, "mkdir --blocks 3200 8:D"), "8:D: not enough contiguous free space for 3200 blocks\nDelete files or use a smaller --blocks");
    run(&mut s, "mkdir --blocks 400 8:data").unwrap();
    run(&mut s, "mkdir --blocks 120 8:data/inner").unwrap();
    run(&mut s, &format!("put {} 8:data", f.display())).unwrap();
    run(&mut s, &format!("put {} 8:data/inner/G", f.display())).unwrap();
    // A name with a / that isn't a directory's.
    run(&mut s, &format!("put {} 8:data/a/b", f.display())).unwrap();
    assert_eq!(listing(&mut s, "8:DATA/").len(), 3);
    assert_eq!(listing(&mut s, "8:data/inner"), ["4    \"G\"                SEQ"]);

    s.cd(Some("8:data/inner")).unwrap();
    assert_eq!(s.prompt(), "8:data/inner> ");
    run(&mut s, "cp g h").unwrap();
    assert_eq!(e(&mut s, "mv g /g"), "mv moves within a single directory on a CBM DOS disk");
    s.cd(Some("/")).unwrap();
    assert_eq!(s.prompt(), "TEST DISK:DATA> ");
    s.cd(Some("//")).unwrap_err();
    s.cd(Some("/")).unwrap();
    assert!(s.cd(Some("/")).unwrap_err().ends_with("goes above the root"));

    assert_eq!(e(&mut s, "rm 8:data"), "8:data: directory not empty");
    let out = dir.join("out");
    run(&mut s, &format!("get -r 8:data {}", out.display())).unwrap();
    assert_eq!(pc_files(&out.join("INNER")).len(), 2);
    // Back to another disk, where the directories have to be made.
    let other = image(&dir, "other.d81");
    let mut o = session(&other);
    let put = format!("put -r {} 8:data", out.display());
    assert_eq!(e(&mut o, &put), "8:data: not found\nUse mkdir --blocks to create it");
    run(&mut o, "mkdir --blocks 400 8:data").unwrap();
    run(&mut o, "mkdir --blocks 120 8:data/inner").unwrap();
    run(&mut o, &put).unwrap();
    assert_eq!(listing(&mut o, "8:data").len(), 3);
    // cp makes them the same size.
    let args = Line::try_parse_from(["cp", "-r", "8:data", "8:copy"]).unwrap().command;
    let mut third = session(&image(&dir, "third.d81"));
    let FileCommand::Cp(args) = args else { unreachable!() };
    third.copy_from(&mut o, &args).unwrap();
    assert_eq!(listing(&mut third, "8:"), ["400  \"COPY\"             CBM"]);
    assert_eq!(listing(&mut third, "8:copy/inner").len(), 2);
    let mut small = session(&image(&dir, "small.d64"));
    assert_eq!(small.copy_from(&mut o, &args).unwrap_err(), "8:data: directories require a .d81 file");
}

#[test]
fn text() {
    let dir = pc_dir("cbm-text");
    let mut s = session(&image(&dir, "text.d64"));
    std::fs::write(dir.join("notes.seq"), "Hello,\r\nC64\n").unwrap();
    std::fs::write(dir.join("records.cvt"), RECORDS).unwrap();
    let d = dir.display();
    run(&mut s, &format!("put --to-petscii {d}/notes.seq 8:")).unwrap();
    run(&mut s, "type --to-ascii 8:notes").unwrap();
    run(&mut s, &format!("get 8:notes {d}/raw")).unwrap();
    assert_eq!(std::fs::read(dir.join("raw")).unwrap(), b"\xC8ELLO,\r\xC364\r");
    run(&mut s, &format!("get --to-ascii 8:notes {d}/back")).unwrap();
    assert_eq!(std::fs::read(dir.join("back")).unwrap(), b"Hello,\nC64\n");
    let e = run(&mut s, &format!("put --to-petscii {d}/records.cvt 8:")).unwrap_err();
    assert_eq!(e, format!("{d}/records.cvt: --to-petscii can't be used with a GEOS file"));
    let e = run(&mut s, &format!("put --file-type prg {d}/records.cvt 8:")).unwrap_err();
    assert_eq!(e, format!("{d}/records.cvt: --file-type can't be used with a GEOS file"));
    run(&mut s, &format!("put {d}/records.cvt 8:g")).unwrap();
    assert_eq!(run(&mut s, &format!("get --to-ascii 8:g {d}")).unwrap_err(), "8:g: --to-ascii can't be used with a GEOS file");
    assert_eq!(run(&mut s, "type --to-ascii 8:g").unwrap_err(), "8:g: --to-ascii can't be used with a GEOS file");
    assert_eq!(run(&mut s, &format!("get 8:g {d}/g.bin")).unwrap_err(), "8:g: the PC file's extension must be .cvt");
}

#[test]
fn options_with_an_amiga_disk() {
    let mut s = Session::open(Arc::new(Disk::new(crate::fs::ffs::tests::unsynced(&crate::fs::ffs::tests::image("cbm-options.hdf", 16, 3))))).unwrap();
    for (line, want) in [
        ("get --pc64 DH0:x", "--pc64 requires a CBM DOS disk"),
        ("get --to-ascii DH0:x", "--to-ascii requires a CBM DOS or Apple II disk"),
        ("type --to-ascii DH0:x", "--to-ascii requires a CBM DOS or Apple II disk"),
        ("put --to-petscii x DH0:", "--to-petscii requires a CBM DOS disk"),
        ("put --file-type seq x DH0:", "--file-type requires a CBM DOS disk"),
        ("mkdir --blocks 120 DH0:x", "--blocks requires a CBM DOS disk"),
        ("validate", "validate requires a CBM DOS disk"),
    ] {
        assert_eq!(run(&mut s, line).unwrap_err(), want);
    }
}

/// A disk with files to select: two that aren't closed or are locked, and on a
/// D81 an empty directory and one with a file.
fn with_files(dir: &Path, disk: &str) -> Session {
    let path = image(dir, disk);
    let mut s = session(&path);
    let create = |s: &mut Session, path: &[&str], a: Attributes| {
        s.fs(0).unwrap().create(path, 3, &mut &b"abc"[..], &fs::Attributes::Cbm(a)).unwrap();
    };
    for name in ["BOOT", "BLOCK", "OTHER", "BASIC"] {
        let mut a = Attributes::new(FileType::Prg);
        a.locked = name == "BLOCK";
        create(&mut s, &[name], a);
    }
    if disk.ends_with("d81") {
        run(&mut s, "mkdir --blocks 120 8:bare").unwrap();
        run(&mut s, "mkdir --blocks 120 8:busy").unwrap();
        create(&mut s, &["BUSY", "INSIDE"], Attributes::new(FileType::Seq));
    }
    s
}

fn names_of(s: &mut Session, dir: &str) -> Vec<String> {
    let l = s.resolve(dir).unwrap();
    s.fs(0).unwrap().list(&l.names()).unwrap().into_iter().map(|e| e.name).collect()
}

#[test]
fn patterns_in_each_command() {
    let dir = pc_dir("cbm-patterns");
    let d = dir.display().to_string();
    for disk in ["pattern.d64", "pattern.d81"] {
        let is_1581 = disk.ends_with("d81");
        let mut s = with_files(&dir, disk);
        let out = dir.join(format!("out-{disk}"));
        std::fs::create_dir(&out).unwrap();
        let o = out.display().to_string();

        let program = |s: &mut Session, text: &str| {
            let (at, pattern) = s.pattern(text).unwrap().unwrap();
            s.program(&at, Only::Pattern(pattern)).unwrap()
        };
        let lines = program(&mut s, "8:b*");
        assert_eq!(lines[1], "1    \"BOOT\"             PRG");
        assert_eq!(lines[2], "1    \"BLOCK\"            PRG<");
        assert_eq!(lines.len(), if is_1581 { 7 } else { 5 });
        // A pattern that selects nothing has the title and the free blocks.
        assert_eq!(program(&mut s, "8:q*").len(), 2);
        run(&mut s, "ls 8:b*").unwrap();
        run(&mut s, "ls 8:q*").unwrap();

        // Directories require -r.
        run(&mut s, &format!("get 8:b* {o}")).unwrap();
        assert_eq!(pc_files(&out).into_keys().collect::<Vec<_>>(), ["BASIC.prg", "BLOCK.prg", "BOOT.prg"]);
        if is_1581 {
            run(&mut s, &format!("get -r --yes 8:b* {o}")).unwrap();
            assert_eq!(pc_files(&out.join("BUSY")).into_keys().collect::<Vec<_>>(), ["INSIDE.seq"]);
        }
        assert_eq!(run(&mut s, &format!("get 8:b* {d}/one.prg")).unwrap_err(), format!("{d}/one.prg: not a directory"));
        // One match is one file.
        run(&mut s, &format!("get 8:bo* {d}/{disk}.bin")).unwrap();
        assert_eq!(std::fs::read(dir.join(format!("{disk}.bin"))).unwrap(), b"abc");

        for command in ["get 8:q*", "type 8:q*", "rm 8:q*", "cp 8:q* 8:x", "cd"] {
            let e = if command == "cd" { s.cd(Some("8:q*")).unwrap_err() } else { run(&mut s, command).unwrap_err() };
            assert_eq!(e, "8:q*: not found", "{command}");
        }
        for command in ["mv 8:b* 8:x", "mv 8:boot 8:b*", "mkdir --blocks 120 8:b*", &format!("put {d}/{disk}.bin 8:b*")] {
            let e = run(&mut s, command).unwrap_err();
            let want = if command.starts_with("mkdir") && !is_1581 { "8:b*" } else { "8:b*: names can't contain , * ? = or :" };
            assert!(e.starts_with(want), "{command}: {e}");
        }
        run(&mut s, "type 8:b*").unwrap();
        assert_eq!(run(&mut s, "cp 8:b* 8:x").unwrap_err(), "8:x: not a directory");
        assert_eq!(run(&mut s, "cp 8:b* 8:").unwrap_err(), "8:BOOT: source and destination are the same");
        run(&mut s, "cp 8:bo* 8:copy").unwrap();
        assert!(names_of(&mut s, "8:").contains(&"COPY".to_string()));

        // To another disk.
        let mut other = session(&image(&dir, &format!("other-{disk}")));
        let args = |line: &str| match Line::try_parse_from(line.split(' ')).unwrap().command {
            FileCommand::Cp(a) => a,
            _ => unreachable!(),
        };
        other.copy_from(&mut s, &args("cp 8:b* 8:")).unwrap();
        assert_eq!(names_of(&mut other, "8:"), ["BOOT", "BLOCK", "BASIC"]);
        if is_1581 {
            other.copy_from(&mut s, &args("cp -r --yes --force 8:b* 8:")).unwrap();
            assert_eq!(names_of(&mut other, "8:busy"), ["INSIDE"]);
            // The end of a name counts on a 1581.
            assert_eq!(run(&mut s, "rm --yes 8:b*x").unwrap_err(), "8:b*x: not found");
            s.cd(Some("8:bu*")).unwrap();
            assert_eq!(s.prompt(), "8:BUSY> ");
            run(&mut s, "type in*").unwrap();
            s.cd(Some("/")).unwrap();
            assert_eq!(s.cd(Some("8:b*")).unwrap_err(), "8:BOOT: not a directory");
        }

        // Locked files and a directory with a file in it stay.
        run(&mut s, "rm --yes 8:b*").unwrap();
        let left = if is_1581 { vec!["BLOCK", "OTHER", "COPY", "BUSY"] } else { vec!["BLOCK", "OTHER", "COPY"] };
        let mut got = names_of(&mut s, "8:");
        got.sort();
        let mut want = left.clone();
        want.sort();
        assert_eq!(got, want);
        run(&mut s, "rm --yes --force 8:b*").unwrap();
        assert!(!names_of(&mut s, "8:").contains(&"BLOCK".to_string()));
        run(&mut s, "rm --yes 8:*").unwrap();
        assert_eq!(names_of(&mut s, "8:"), if is_1581 { vec!["BUSY"] } else { vec![] });
    }
}

/// Two files can have the same name after the power fails while one is renamed to the other.
/// A pattern deletes both.
#[test]
fn a_pattern_deletes_two_files_with_the_same_name() {
    let dir = pc_dir("cbm-same-name");
    let path = image(&dir, "same.d64");
    std::fs::write(dir.join("f.prg"), [7; 5000]).unwrap();
    let mut s = session(&path);
    let free = s.fs(0).unwrap().free_blocks().unwrap();
    for name in ["AA", "AB", "KEPT"] {
        run(&mut s, &format!("put {} 8:{name}", dir.join("f.prg").display())).unwrap();
    }
    drop(s);
    let mut data = std::fs::read(&path).unwrap();
    // The second entry's name.
    data[0x16600 + 32 + 5 + 1] = b'A';
    std::fs::write(&path, data).unwrap();
    let mut s = session(&path);
    assert_eq!(names_of(&mut s, "8:"), ["AA", "AA", "KEPT"]);
    run(&mut s, "rm --yes 8:A*").unwrap();
    assert_eq!(names_of(&mut s, "8:"), ["KEPT"]);
    assert_eq!(s.fs(0).unwrap().free_blocks().unwrap(), free - 20);
}

/// An Amiga's names can have * and ? in them.
#[test]
fn an_amiga_name_is_not_a_pattern() {
    let path = crate::fs::ffs::tests::image("cbm-amiga-names.hdf", 16, 3);
    let mut s = Session::open(Arc::new(Disk::new(crate::fs::ffs::tests::unsynced(&path)))).unwrap();
    let dir = pc_dir("cbm-amiga-names");
    std::fs::write(dir.join("f"), b"x").unwrap();
    for name in ["a*", "ab", "a?"] {
        run(&mut s, &format!("put {} DH0:{name}", dir.join("f").display())).unwrap();
    }
    run(&mut s, "rm DH0:a*").unwrap();
    assert_eq!(run(&mut s, "rm DH0:*").unwrap_err(), "DH0:*: not found");
    let mut left = s.fs(0).unwrap().list(&[]).unwrap().into_iter().map(|e| e.name).collect::<Vec<_>>();
    left.sort();
    assert_eq!(left, ["a?", "ab"]);
}

/// A sector that is written no longer has an error, and every other one keeps its
/// own.
#[test]
fn a_written_sector_has_no_error() {
    let dir = pc_dir("cbm-errors");
    let f = dir.join("notes.seq");
    std::fs::write(&f, bytes(600, 1)).unwrap();
    for (name, larger) in [("a.d64", 0), ("forty.d64", 196_608), ("a.d71", 0), ("a.d81", 0)] {
        let path = image(&dir, name);
        let mut first = session(&path);
        run(&mut first, &format!("put {} 8:open", f.display())).unwrap();
        run(&mut first, &format!("put {} 8:old", f.display())).unwrap();
        let mut start = std::fs::read(&path).unwrap();
        let entry = if name.ends_with("d81") { 0x61800 + 3 * 256 } else { 0x16600 };
        assert_eq!(start[entry + 2], 0x81);
        start[entry + 2] = 0x01;
        start.resize(start.len().max(larger), 0);
        let sectors = start.len() / 256;
        // Every sector has error 23, whose byte is 5.
        let size = start.len() + sectors;
        start.resize(size, 5);

        let options = |name| Options { name: Some(name), id: Some("E1"), ..Options::default() };
        let format = |quick| {
            let disk = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
            assert!(crate::floppy::format(&disk, Some(&path), options("Again"), quick, true).unwrap());
        };
        let mut commands = vec![
            format!("put {} 8:new", f.display()),
            "cp 8:old 8:copy".into(),
            "mv 8:old 8:moved".into(),
            "rm 8:old".into(),
            "validate".into(),
        ];
        if name.ends_with("d81") {
            commands.push("mkdir --blocks 120 8:dir".into());
        }
        commands.extend(["quick".to_string(), "full".to_string(), "ls 8:".to_string()]);
        for command in commands {
            std::fs::write(&path, &start).unwrap();
            match command.as_str() {
                "quick" => format(true),
                "full" => format(false),
                line => run(&mut session(&path), line).unwrap(),
            }
            let got = std::fs::read(&path).unwrap();
            assert_eq!(got.len(), size, "{name}: {command}");
            let mut written = 0;
            for n in 0..sectors {
                let changed = got[n * 256..][..256] != start[n * 256..][..256];
                let error = got[sectors * 256 + n];
                assert!(error == 1 || error == 5 && !changed, "{name}: {command}: sector {n} has {error}");
                written += (error == 1) as usize;
            }
            match command.as_str() {
                "full" => assert_eq!(written, sectors, "{name}"),
                "ls 8:" => assert!(got == start, "{name}"),
                _ => assert!((1..20).contains(&written), "{name}: {command}: {written} written"),
            }
        }
    }
}

/// `cp -r` to a disk without directories checks for them before it copies a file.
#[test]
fn cp_checks_for_directories_first() {
    let dir = pc_dir("cbm-cp-dirs");
    let f = dir.join("f");
    std::fs::write(&f, bytes(300, 1)).unwrap();
    let mut from = session(&image(&dir, "from.d81"));
    run(&mut from, &format!("put {} 8:first", f.display())).unwrap();
    run(&mut from, "mkdir --blocks 120 8:sub").unwrap();
    run(&mut from, &format!("put {} 8:sub/inside", f.display())).unwrap();
    let copy = |to: &mut Session, from: &mut Session, line: &str| {
        let FileCommand::Cp(args) = Line::try_parse_from(line.split(' ')).unwrap().command else { unreachable!() };
        to.copy_from(from, &args)
    };
    for disk in ["to.d64", "to.d71"] {
        let mut to = session(&image(&dir, disk));
        let want = "8:sub: directories require a .d81 file".to_string();
        for line in ["cp -r 8: 8:", "cp -r 8:* 8:", "cp -r 8:sub 8:", "cp -r 8:sub 8:new"] {
            assert_eq!(copy(&mut to, &mut from, line).unwrap_err().to_lowercase(), want.to_lowercase(), "{line}");
            assert!(names_of(&mut to, "8:").is_empty(), "{disk}: {line}");
        }
        // Without -r a pattern leaves the directory out.
        copy(&mut to, &mut from, "cp 8:* 8:").unwrap();
        assert_eq!(names_of(&mut to, "8:"), ["FIRST"]);
    }
    // A 1581 disk gets the directory.
    let mut to = session(&image(&dir, "to.d81"));
    copy(&mut to, &mut from, "cp -r 8: 8:").unwrap();
    assert_eq!(names_of(&mut to, "8:"), ["FIRST", "SUB"]);
}

/// An error is about the file that is wrong, which can be the PC's.
#[test]
fn a_convert_file_that_was_cut_short() {
    let dir = pc_dir("cbm-cut-short");
    let mut s = session(&image(&dir, "cut.d64"));
    let f = dir.join("desktop.cvt");
    for (len, why) in [(300, "not a Convert file"), (RECORDS.len() - 1, "the file is damaged")] {
        std::fs::write(&f, &RECORDS[..len]).unwrap();
        let e = run(&mut s, &format!("put {} 8:", f.display())).unwrap_err();
        assert_eq!(e, format!("{}: {why}", f.display()));
        assert!(names_of(&mut s, "8:").is_empty());
    }
}

#[test]
fn a_partition_without_a_directory() {
    let dir = pc_dir("cbm-partition");
    let path = image(&dir, "part.d81");
    run(&mut session(&path), "mkdir --blocks 120 8:old").unwrap();
    let f = dir.join("f");
    std::fs::write(&f, b"x").unwrap();
    let mut b = std::fs::read(&path).unwrap();
    // Its size in the directory entry: one no directory has, then past the disk's end.
    let size = 0x61800 + 3 * 256 + 0x1E;
    assert_eq!(b[size..size + 2], [120, 0]);
    b[size] = 100;
    std::fs::write(&path, &b).unwrap();
    let mut s = session(&path);
    let put = format!("put --yes {} 8:old", f.display());
    for line in [put.as_str(), "type 8:old"] {
        assert_eq!(run(&mut s, line).unwrap_err(), "8:old: not a file or directory");
    }
    assert_eq!(run(&mut s, "type --to-ascii 8:old").unwrap_err(), "8:old: --to-ascii can't be used with a partition");
    b[size] = 120;
    // The directory of tracks 78 to 80.
    let header = 77 * 40 * 256;
    b[header..header + 256].fill(0);
    std::fs::write(&path, &b).unwrap();
    assert_eq!(run(&mut session(&path), "ls 8:old").unwrap_err(), "8:old: the directory hasn't been formatted");
    b[size..size + 2].copy_from_slice(&[0, 4]);
    std::fs::write(&path, &b).unwrap();
    let mut s = session(&path);
    assert_eq!(run(&mut s, "rm 8:old").unwrap_err(), "8:old: the partition extends beyond the end of the disk");
    assert_eq!(run(&mut s, "validate").unwrap_err(), "8:OLD: the partition extends beyond the end of the disk");
}

/// The drive's DOS writes only to its own version.
#[test]
fn a_disk_with_another_dos_version() {
    let dir = pc_dir("cbm-version");
    let f = dir.join("new");
    std::fs::write(&f, b"x").unwrap();
    for (name, at, required) in [("version.d64", 0x16500, "A"), ("version.d81", 0x61800, "D")] {
        let path = image(&dir, name);
        run(&mut session(&path), &format!("put {} 8:old", f.display())).unwrap();
        for (version, shown) in [(b'E', "E"), (0x55, "U"), (0, "$00")] {
            let mut b = std::fs::read(&path).unwrap();
            b[at + 2] = version;
            std::fs::write(&path, b).unwrap();
            let mut s = session(&path);
            let put = format!("put {} 8:new", f.display());
            for line in [put.as_str(), "rm 8:old", "mv 8:old 8:new", "cp 8:old 8:new", "validate"] {
                let want = "write-protected. The disk's DOS version is";
                let want = format!("{}: {want} {shown}, and writing requires version {required}", path.display());
                assert_eq!(run(&mut s, line).unwrap_err(), want);
            }
        }
    }
}

/// An entire disk copied into a directory that isn't there.
#[test]
fn a_disk_copied_to_a_new_directory() {
    let dir = pc_dir("cbm-cp-new");
    let mut to = session(&image(&dir, "to.d81"));
    for from in ["from.d64", "from.d71", "from.d81"] {
        let mut from = session(&image(&dir, from));
        let FileCommand::Cp(args) = Line::try_parse_from(["cp", "-r", "8:", "8:NEW"]).unwrap().command else { unreachable!() };
        assert_eq!(to.copy_from(&mut from, &args).unwrap_err(), "8:NEW: not found\nUse mkdir --blocks to create it");
    }
}

/// An image of the wrong size isn't read as a hard disk, which `format` would write.
#[test]
fn an_image_file_that_was_cut_short() {
    let dir = pc_dir("cbm-sizes");
    for (name, sizes) in [
        ("disk.adf", "901120 or 1802240"),
        ("game.d64", "174848, 175531, 196608 or 197376"),
        ("game.d71", "349696 or 351062"),
        ("game.d81", "819200 or 822400"),
        ("game.d67", "176640"),
        ("game.d80", "533248"),
        ("game.d82", "1066496"),
        ("game.d90", "5013504 or 7520256"),
    ] {
        let path = dir.join(name);
        for len in [512, 90112, 512 * 1759, 1 << 21] {
            std::fs::write(&path, vec![0; len]).unwrap();
            let e = FileBackend::open(&path).err().unwrap();
            assert_eq!(e, format!("{}: size must be {sizes} bytes", path.display()));
        }
    }
    // Each of the sizes is one.
    for (name, len) in [("disk.adf", 1_802_240), ("game.d64", 197_376), ("game.d71", 351_062), ("game.d81", 822_400)] {
        std::fs::write(dir.join(name), vec![0; len]).unwrap();
        assert!(FileBackend::open(&dir.join(name)).is_ok(), "{name}");
    }
}

/// A Commodore image whose size isn't a multiple of a hard disk's sector.
#[test]
fn an_image_file_with_another_extension() {
    let dir = pc_dir("cbm-extensions");
    for (extension, sizes) in
        [("d64", &[174_848, 175_531, 197_376][..]), ("d71", &[351_062]), ("d81", &[822_400])]
    {
        for &len in sizes {
            for name in ["disk.img", "disk"] {
                let path = dir.join(name);
                std::fs::write(&path, vec![0; len]).unwrap();
                let e = FileBackend::open(&path).err();
                if len % 512 == 0 {
                    assert!(e.is_none(), "{len}");
                } else {
                    assert_eq!(e.unwrap(), format!("{}: the extension must be .{extension}", path.display()));
                }
            }
        }
    }
    let path = dir.join("other.img");
    std::fs::write(&path, vec![0; 1000]).unwrap();
    assert_eq!(FileBackend::open(&path).err().unwrap(), format!("{}: size is not a multiple of 512 bytes", path.display()));
}

/// A hard disk image that was cut short, whose partition is longer than it is.
#[test]
fn a_hard_disk_image_that_was_cut_short() {
    let path = crate::fs::ffs::tests::image("cut-short.hdf", 16, 3);
    let len = std::fs::metadata(&path).unwrap().len();
    for len in [len - 512, len / 2, 65536] {
        std::fs::OpenOptions::new().write(true).open(&path).unwrap().set_len(len).unwrap();
        let mut s = session(&path);
        for line in ["ls DH0:", "type DH0:x", "rm DH0:x", "mkdir DH0:x", "mv DH0:x DH0:y"] {
            assert_eq!(run(&mut s, line).unwrap_err(), "DH0: the partition extends beyond the end of the disk", "{line} {len}");
        }
        run(&mut s, "info --free").unwrap();
    }
}

/// `mv`, `put` and `mkdir` fail about the path that is wrong.
#[test]
fn errors_about_a_new_name_or_its_directory() {
    let dir = pc_dir("amiga-names");
    let path = dir.join("names.adf");
    let empty = crate::fs::ffs::volume::empty_volume(1760, 0x444F_5303, b"Names", DateStamp::now());
    std::fs::write(&path, empty).unwrap();
    let f = dir.join("note.txt");
    std::fs::write(&f, b"x").unwrap();
    let mut s = session(&path);
    let put = |to: &str| format!("put {} {to}", f.display());
    run(&mut s, &put("DF0:note.txt")).unwrap();
    run(&mut s, "mkdir DF0:games").unwrap();
    run(&mut s, "mkdir DF0:games/a").unwrap();
    run(&mut s, "mkdir DF0:x").unwrap();
    let mut e = |line: &str| run(&mut s, line).unwrap_err();
    let long = "n".repeat(31);
    assert_eq!(e(&format!("mv DF0:note.txt DF0:{long}")), format!("DF0:{long}: names can be a maximum of 30 characters"));
    assert_eq!(e("mv --yes DF0:x DF0:note.txt"), "DF0:note.txt: already exists");
    assert_eq!(e("mkdir DF0:games"), "DF0:games: already exists");
    assert_eq!(e("mv DF0:games DF0:games/a/b"), "DF0:games: a directory can't be moved into itself");
    assert_eq!(e("mv DF0: DF0:x/y"), "DF0: the root can't be moved");
    for line in [put("DF0:nodir/x"), put("DF0:nodir/sub/x"), "mkdir DF0:nodir/x".into(), "mv DF0:x DF0:nodir/x".into(), "cp DF0:note.txt DF0:nodir/x".into()] {
        assert_eq!(e(&line), "DF0:nodir: not found", "{line}");
    }
    assert_eq!(e(&put("Names:games/none/x")), "Names:games/none: not found");
    assert_eq!(e("mv DF0:none DF0:x"), "DF0:none: not found");
    // In the shell's current directory a path isn't typed in full.
    s.cd(Some("DF0:games")).unwrap();
    assert_eq!(run(&mut s, &put("none/x")).unwrap_err(), "Names:games/none: not found");
    s.cd(Some("Names:")).unwrap();
    assert_eq!(run(&mut s, "mkdir none/x").unwrap_err(), "Names:none: not found");
}

/// A damaged map is about the volume, so the error has the partition's name.
#[test]
fn info_reports_the_partition_with_a_damaged_map() {
    let dir = pc_dir("amiga-info");
    let path = dir.join("map.adf");
    let mut b = crate::fs::ffs::volume::empty_volume(1760, 0x444F_5303, b"Map", DateStamp::now());
    // The first long of the bitmap block, which is after the root block.
    b[881 * 512 + 4] ^= 0xFF;
    std::fs::write(&path, b).unwrap();
    assert_eq!(run(&mut session(&path), "info --free").unwrap_err(), "DF0: bitmap block 881 is damaged");
}

/// Every file command on the disks of IEEE-488 drives.
#[test]
fn commands_on_ieee_488_disks() {
    let dir = pc_dir("cbm-ieee");
    for (name, size, free, title) in [
        ("a.d67", 176_640, 670, "0 \"MINE            \" ID  1"),
        ("a.d80", 533_248, 2052, "0 \"MINE            \" ID 2C"),
        ("a.d82", 1_066_496, 4133, "0 \"MINE            \" ID 2C"),
        ("9060.d90", 5_013_504, 19_441, "0 \"MINE            \" ID 3A"),
        ("9090.d90", 7_520_256, 29_162, "0 \"MINE            \" ID 3A"),
    ] {
        let path = dir.join(name);
        // What was on the disk before it is formatted.
        std::fs::write(&path, vec![0x55; size]).unwrap();
        let disk = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
        let options = |name| Options { name: Some(name), id: Some("ID"), ..Options::default() };
        assert!(crate::floppy::format(&disk, Some(&path), options("Mine"), false, true).unwrap(), "{name}");
        assert_eq!(std::fs::metadata(&path).unwrap().len(), size as u64);
        let empty = std::fs::read(&path).unwrap();

        let (notes, big) = (bytes(700, 1), bytes(100_000, 2));
        std::fs::write(dir.join("notes.seq"), &notes).unwrap();
        std::fs::write(dir.join("big.prg"), &big).unwrap();
        let mut s = session(&path);
        let put = |file: &str| format!("put {} 8:", dir.join(file).display());
        for command in [
            "info", "info --free", &put("notes.seq"), &put("big.prg"), "cp 8:notes 8:two", "mv 8:two 8:three", "type 8:three",
            "ls", "ls 8:n*", "validate",
        ] {
            run(&mut s, command).unwrap_or_else(|e| panic!("{name}: {command}: {e}"));
        }
        assert_eq!(names_of(&mut s, "8:"), ["NOTES", "BIG", "THREE"], "{name}");
        let blocks = 3 + 394 + 3;
        assert_eq!(s.fs(0).unwrap().free_blocks().unwrap(), free - blocks, "{name}");
        let l = s.resolve("8:").unwrap();
        let lines = s.listing(&l, "8:", Default::default()).unwrap();
        assert!(lines[0].contains(title) || lines[0].replace("\x1b[7m", "").replace("\x1b[0m", "") == title, "{:?}", lines[0]);
        for (file, data) in [("three", &notes), ("big", &big)] {
            let to = dir.join(format!("got-{file}"));
            run(&mut s, &format!("get --yes 8:{file} {}", to.display())).unwrap();
            assert!(std::fs::read(to).unwrap() == *data, "{name} {file}");
        }
        let e = run(&mut s, "mkdir --blocks 120 8:dir").unwrap_err();
        assert!(e.ends_with(": directories require a .d81 file"), "{e}");
        for file in ["notes", "three", "big"] {
            run(&mut s, &format!("rm 8:{file}")).unwrap();
        }
        assert_eq!(s.fs(0).unwrap().free_blocks().unwrap(), free, "{name}");
        // A quick format writes the empty disk's directory and map again.
        assert!(crate::floppy::format(&disk, Some(&path), options("Mine"), true, true).unwrap());
        let got = std::fs::read(&path).unwrap();
        let differ = got.chunks(256).zip(empty.chunks(256)).filter(|(a, b)| a != b && b.iter().any(|&b| b != 0)).count();
        assert_eq!(differ, 0, "{name}");
    }
    // A hard disk is one of two sizes, so only a file that is there is formatted.
    assert!(crate::image::for_file(Path::new("new.d90")).unwrap().only_layout().is_none());
}

//! Apple II files on empty disks, in image files and in simulated drives.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::thread;

use clap::Parser;

use super::*;
use crate::backend::FileBackend;
use crate::codes::{BYE, FORMAT_TRACK, READ, WRITE};
use crate::files::{FileCommand, Session};
use crate::floppy;
use crate::fs::ffs::tests::bytes;
use crate::image;
use crate::layout::apple;
use crate::pipe::{Connection, Reason};
use crate::sim::apple::{Block, DiskII, DiskIIs};
use crate::sim::{self, Action, Amiga, Config};

fn path(name: &str) -> PathBuf {
    // Each test has its own, because they run at the same time.
    let test = thread::current().name().unwrap_or_default().rsplit(':').next().unwrap_or_default().to_string();
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp/apple").join(test);
    std::fs::create_dir_all(&dir).unwrap();
    dir.join(name)
}

fn file(name: &str, data: &[u8]) -> PathBuf {
    let p = path(name);
    std::fs::write(&p, data).unwrap();
    p
}

/// An empty DOS 3.3 disk without DOS on it, in DOS 3.3's order.
fn dos33_disk() -> Vec<u8> {
    let mut d = vec![0; 143_360];
    let vtoc = dos33::vtoc(16) as usize * SECTOR_SIZE;
    d[vtoc + 1..vtoc + 7].copy_from_slice(&[17, 15, 3, 0, 0, 254]);
    d[vtoc + 0x27] = 122;
    d[vtoc + 0x30..vtoc + 0x38].copy_from_slice(&[18, 1, 0, 0, 35, 16, 0, 1]);
    for track in (1..35).filter(|&t| t != 17) {
        d[vtoc + 0x38 + track * 4..][..2].fill(0xFF);
    }
    for sector in 2..16 {
        d[vtoc + sector * SECTOR_SIZE + 1..][..2].copy_from_slice(&[17, sector as u8 - 1]);
    }
    d
}

/// An empty ProDOS disk, in ProDOS's order.
fn prodos_disk(name: &str) -> Vec<u8> {
    let mut d = vec![0; 143_360];
    for (block, before, after) in [(2, 0, 3), (3, 2, 4), (4, 3, 5), (5, 4, 0)] {
        (d[block * 512], d[block * 512 + 2]) = (before, after);
    }
    let own = &mut d[2 * 512 + 4..][..39];
    own[0] = 0xF0 | name.len() as u8;
    own[1..1 + name.len()].copy_from_slice(name.as_bytes());
    own[0x1E..0x27].copy_from_slice(&[0xC3, 39, 13, 0, 0, 6, 0, 0x18, 1]);
    d[6 * 512] = 0x01;
    d[6 * 512 + 1..6 * 512 + 35].fill(0xFF);
    d
}

#[derive(Parser)]
struct Line {
    #[command(subcommand)]
    command: FileCommand,
}

fn command(line: &[&str]) -> FileCommand {
    Line::try_parse_from([&["or-dm"], line].concat()).unwrap().command
}

fn disk(image: &Path) -> Arc<Disk> {
    Arc::new(Disk::new(Box::new(FileBackend::open(image).unwrap())))
}

fn run(image: &Path, line: &[&str]) -> Result<(), String> {
    Session::open(disk(image))?.run(&command(line))
}

fn catalog(image: &Path) -> Vec<String> {
    let d = disk(image);
    let dev = Device::new(d.clone(), 0, d.size(), d.sector_size(), 0);
    match dos_of(&d).unwrap().unwrap() {
        Dos::Dos33 | Dos::Dos32 => dos33::open(dev, 254).unwrap().catalog(&[], None).unwrap(),
        Dos::ProDos => prodos::open(dev).unwrap().catalog(&[], None).unwrap(),
    }
}

/// `10 PRINT "HELLO"`, as Applesoft stores it.
const PROGRAM: &[u8] = &[0x0E, 0x08, 10, 0, 0xBA, b'"', b'H', b'E', b'L', b'L', b'O', b'"', 0, 0, 0];

#[test]
fn each_type_keeps_its_name_and_contents() {
    let dos = file("types.dsk", &dos33_disk());
    let pro = file("types.po", &prodos_disk("WORK"));
    let back = path("types-back");
    let _ = std::fs::remove_dir_all(&back);
    std::fs::create_dir_all(&back).unwrap();
    let all: Vec<u8> = (0..700u32).map(|n| (n % 251) as u8 + 1).collect();
    for (name, data, on_dos) in [
        ("LOGO_0x2000.bin", &all[..], true),
        ("EMPTY_0x0300.bin", &[], true),
        ("HELLO.bas", PROGRAM, true),
        ("LETTER.txt", b"HI\r", true),
        ("RECORDS_0x0010.txt", &all[..40], false),
        ("OLD.int", &all[..9], true),
        ("START.sys", &all[..600], false),
        ("ODD.0xc1", &all[..5], false),
        ("NAME_0x2000_0x4000.bin", &all[..3], false),
    ] {
        let pc = file(name, data);
        for image in [&dos, &pro] {
            let stem = name.split_once('.').unwrap().0;
            let on_disk = if name.starts_with("NAME") { "NAME_0x2000" } else { stem.split_once("_0x").map_or(stem, |s| s.0) };
            let r = run(image, &["put", "--yes", pc.to_str().unwrap(), "S6D1:"]);
            if image == &dos && !on_dos {
                assert!(r.is_err() || !name.contains(".sys") && !name.contains(".0x"), "{name}");
                continue;
            }
            // ProDOS doesn't allow the _ in this one's name.
            if name.starts_with("NAME") {
                assert!(r.unwrap_err().ends_with("names can't contain _"));
                continue;
            }
            r.unwrap();
            run(image, &["get", "--yes", &format!("S6D1:{on_disk}"), back.to_str().unwrap()]).unwrap();
            assert_eq!(std::fs::read(back.join(name)).unwrap(), data, "{name}");
        }
    }
}

#[test]
fn listings() {
    let dos = file("list.dsk", &dos33_disk());
    let pc = file("LOGO_0x2000.bin", &[1; 700]);
    run(&dos, &["put", pc.to_str().unwrap(), "S6D1:"]).unwrap();
    run(&dos, &["put", file("hello.bas", PROGRAM).to_str().unwrap(), "S6D1:"]).unwrap();
    assert_eq!(catalog(&dos), ["DISK VOLUME 254", "", " B 004 LOGO", " A 002 HELLO"]);
    let pro = file("list.po", &prodos_disk("WORK"));
    run(&pro, &["put", pc.to_str().unwrap(), "S6D1:"]).unwrap();
    let lines = catalog(&pro);
    assert_eq!(lines[..4], ["/WORK", "", " NAME           TYPE  BLOCKS  MODIFIED         CREATED          ENDFILE SUBTYPE", ""]);
    assert!(lines[4].starts_with(" LOGO            BIN       3  ") && lines[4].ends_with("      700 A=$2000"), "{}", lines[4]);
    assert_eq!(lines[5..], ["", "BLOCKS FREE:  270     BLOCKS USED:   10     TOTAL BLOCKS:  280"]);
}

#[test]
fn a_dsk_can_be_in_either_order() {
    let po = prodos_disk("WORK");
    let format = |name: &str| image::for_file(Path::new(name)).unwrap();
    let dsk = format("a.po").layout_order(&po, SECTOR_SIZE);
    assert!(dsk != po);
    for (name, data) in [("order.po", &po), ("order.dsk", &po), ("order-dos.dsk", &dsk)] {
        let image = file(name, data);
        let pc = file("ORDER_0x0800.bin", &[7; 1500]);
        run(&image, &["put", pc.to_str().unwrap(), "S6D1:"]).unwrap();
        run(&image, &["get", "--yes", "S6D1:ORDER", path("order.out").to_str().unwrap()]).unwrap();
        assert_eq!(std::fs::read(path("order.out")).unwrap(), [7; 1500], "{name}");
        // The other files' order is as it was.
        assert_eq!(is_in_prodos_order(&std::fs::read(&image).unwrap()), name != "order-dos.dsk", "{name}");
    }
    assert!(!is_in_prodos_order(&dos33_disk()));
}

#[test]
fn directories_on_prodos() {
    let image = file("dirs.po", &prodos_disk("WORK"));
    let pc = file("F_0x0800.bin", &[3; 10]);
    let pc = pc.to_str().unwrap();
    run(&image, &["mkdir", "S6D1:SUB"]).unwrap();
    // More than the 12 its first block has.
    for n in 0..30 {
        run(&image, &["put", pc, &format!("S6D1:SUB/F{n}")]).unwrap();
    }
    run(&image, &["mkdir", "S6D1:SUB/DEEP"]).unwrap();
    run(&image, &["mv", "S6D1:sub/f3", "S6D1:SUB/DEEP/MOVED"]).unwrap();
    run(&image, &["mv", "S6D1:SUB/DEEP", "S6D1:TOP"]).unwrap();
    run(&image, &["cp", "S6D1:TOP/MOVED", "S6D1:"]).unwrap();
    let e = |line: &[&str]| run(&image, line).unwrap_err();
    assert_eq!(e(&["rm", "S6D1:SUB"]), "S6D1:SUB: directory not empty");
    assert_eq!(e(&["mv", "S6D1:SUB", "S6D1:SUB/IN"]), "S6D1:SUB: a directory can't be moved into itself");
    assert_eq!(e(&["mkdir", "S6D1:SUB"]), "S6D1:SUB: already exists");
    assert_eq!(e(&["get", "S6D1:SUB/F3"]), "S6D1:SUB/F3: not found");
    let out = path("dirs-out");
    let _ = std::fs::remove_dir_all(&out);
    run(&image, &["get", "-r", "S6D1:", out.to_str().unwrap()]).unwrap();
    assert_eq!(std::fs::read_dir(out.join("SUB")).unwrap().count(), 29);
    assert!(out.join("TOP/MOVED_0x0800.bin").exists() && out.join("MOVED_0x0800.bin").exists());
    // Everything deleted leaves the disk's map as it was.
    for n in (0..30).filter(|&n| n != 3) {
        run(&image, &["rm", &format!("S6D1:SUB/F{n}")]).unwrap();
    }
    for p in ["SUB", "TOP/MOVED", "TOP", "MOVED"] {
        run(&image, &["rm", &format!("S6D1:{p}")]).unwrap();
    }
    let map = |d: &[u8]| d[6 * 512..7 * 512].to_vec();
    assert_eq!(map(&std::fs::read(&image).unwrap()), map(&prodos_disk("WORK")));
}

#[test]
fn copies_between_dos_33_and_prodos() {
    let dos = file("cp.dsk", &dos33_disk());
    let pro = file("cp.po", &prodos_disk("WORK"));
    run(&dos, &["put", "--to-apple", file("letter.txt", b"Dear Piers\nBye\n").to_str().unwrap(), "S6D1:"]).unwrap();
    run(&dos, &["put", file("LOGO_0x2000.bin", &[9; 300]).to_str().unwrap(), "S6D1:"]).unwrap();
    let text = |image: &Path| {
        let out = path("cp.out");
        run(image, &["get", "--yes", "S6D1:LETTER", out.to_str().unwrap()]).unwrap();
        std::fs::read(out).unwrap()
    };
    assert_eq!(text(&dos), b"Dear Piers\rBye\r".map(|b| b | 0x80));
    for name in ["LETTER", "LOGO"] {
        let FileCommand::Cp(a) = command(&["cp", &format!("S6D1:{name}"), "S6D1:"]) else { unreachable!() };
        let mut to = Session::open(disk(&pro)).unwrap();
        to.copy_from(&mut Session::open(disk(&dos)).unwrap(), &a).unwrap();
    }
    assert_eq!(text(&pro), b"Dear Piers\rBye\r");
    assert!(catalog(&pro)[5].ends_with("      300 A=$2000"));
    let out = path("letter.out");
    for image in [&dos, &pro] {
        run(image, &["get", "--yes", "--to-ascii", "S6D1:LETTER", out.to_str().unwrap()]).unwrap();
        assert_eq!(std::fs::read(&out).unwrap(), b"Dear Piers\nBye\n");
    }
}

#[test]
fn a_name_a_pc_cannot_have_is_an_apple_single_file() {
    let image = file("single.dsk", &dos33_disk());
    run(&image, &["put", file("LOGO_0x2000.bin", &[9; 300]).to_str().unwrap(), "S6D1:"]).unwrap();
    run(&image, &["mv", "S6D1:LOGO", "S6D1:WHAT?"]).unwrap();
    let dir = path("single");
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    run(&image, &["get", "S6D1:WHAT?", dir.to_str().unwrap()]).unwrap();
    let pc = dir.join("WHAT_.as");
    assert_eq!(std::fs::read(&pc).unwrap()[..8], [0, 5, 0x16, 0, 0, 2, 0, 0]);
    let other = file("single-to.dsk", &dos33_disk());
    run(&other, &["put", pc.to_str().unwrap(), "S6D1:"]).unwrap();
    assert_eq!(catalog(&other)[2], " B 003 WHAT?");
}

#[test]
fn what_is_not_allowed() {
    let dos = file("errors.dsk", &dos33_disk());
    let pro = file("errors.po", &prodos_disk("WORK"));
    let plain = file("logo.bin", &[1, 2, 3]);
    let listing = file("listing.bas", b"10 PRINT \"HI\"\n");
    let system = file("start.sys", &[1, 2, 3]);
    let spaced = file("MY FILE.txt", b"HI");
    let put = |image: &Path, args: &[&str]| run(image, &[&["put"], args, &["S6D1:"]].concat()).unwrap_err();
    let p = |p: &PathBuf| p.to_str().unwrap().to_string();
    assert_eq!(put(&dos, &[&p(&plain)]), format!("{}: doesn't have an address. Use --address", p(&plain)));
    assert_eq!(put(&pro, &[&p(&listing)]), format!("{}: not an Applesoft program", p(&listing)));
    assert_eq!(put(&dos, &[&p(&system)]), "S6D1:start: SYS files require a ProDOS disk");
    assert_eq!(put(&pro, &[&p(&spaced)]), "S6D1:MY FILE: names can't contain spaces");
    assert_eq!(put(&pro, &["--to-apple", "--address", "0x300", &p(&plain)]), format!("{}: --to-apple requires a text file", p(&plain)));
    assert_eq!(put(&pro, &["--address", "0x300", &p(&spaced)]), format!("{}: --address requires a binary program", p(&spaced)));
    assert_eq!(put(&dos, &["--to-petscii", &p(&spaced)]), "--to-petscii requires a CBM DOS disk");
    assert_eq!(run(&dos, &["mkdir", "S6D1:SUB"]).unwrap_err(), "S6D1:SUB: directories require a ProDOS disk");
    run(&dos, &["put", "--address", "$300", &p(&plain), "S6D1:"]).unwrap();
    assert_eq!(run(&dos, &["type", "--to-ascii", "S6D1:LOGO"]).unwrap_err(), "S6D1:LOGO: --to-ascii requires a text file");
    assert_eq!(catalog(&dos)[2], " B 002 LOGO");
}

/// An Apple IIe with a disk in each of `drives`.
fn iie(drives: [Option<DiskII>; 2], block: Option<Block>) -> (Connection, DiskIIs, Arc<Mutex<Vec<u8>>>) {
    machine("Apple IIe", 4096, drives, block)
}

fn machine(name: &'static str, max_data: usize, drives: [Option<DiskII>; 2], block: Option<Block>) -> (Connection, DiskIIs, Arc<Mutex<Vec<u8>>>) {
    let (sim_end, client_end) = sim::pair();
    let disk_iis: DiskIIs = Arc::new(Mutex::new(drives));
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = seen.clone();
    let cfg = Config {
        machine: name,
        max_data,
        disk_iis: disk_iis.clone(),
        block: Arc::new(Mutex::new(block)),
        script: Some(Box::new(move |r| {
            log.lock().unwrap().push(r.message_type);
            vec![]
        })),
        ..Config::default()
    };
    thread::spawn(move || Amiga::new(sim_end, cfg).run());
    let c = Connection::on(Box::new(client_end));
    c.session().unwrap();
    (c, disk_iis, seen)
}

fn drive(image: &Path) -> DiskII {
    let file = std::fs::OpenOptions::new().read(true).write(true).open(image).unwrap();
    DiskII { disk: Some(file), volume: 254, ..DiskII::default() }
}

fn in_drive(c: &Connection, name: &str) -> Arc<Disk> {
    Arc::new(Disk::new(Box::new(c.pair(name, name, None).unwrap().0)))
}

/// Sectors that are all different.
fn data() -> Vec<u8> {
    (0..560u32).flat_map(|n| [n.to_le_bytes(); 64].concat()).collect()
}

#[test]
fn a_disk_is_read_and_written_in_each_order() {
    let from = file("rw-from.dsk", &data());
    let to = file("rw-to.dsk", &vec![0; 143_360]);
    let (c, drives, seen) = iie([Some(drive(&from)), Some(drive(&to))], None);
    let (a, b) = (in_drive(&c, "S6D1"), in_drive(&c, "s6d2"));
    for name in ["rw.dsk", "rw.do", "rw.po"] {
        let image = path(name);
        assert!(floppy::read_disk(&a, &image, true).unwrap());
        let same = std::fs::read(&image).unwrap() == data();
        assert_eq!(same, name != "rw.po", "{name}");
        std::fs::write(&to, vec![0; 143_360]).unwrap();
        assert!(floppy::write_disk(&b, &image, true, true).unwrap());
        assert!(std::fs::read(&to).unwrap() == data(), "{name}");
    }
    // The second sector of a PO's first block is DOS 3.3's sector 14.
    assert_eq!(std::fs::read(path("rw.po")).unwrap()[256], 14);
    // Each track is one request.
    assert!(drives.lock().unwrap()[0].as_ref().unwrap().reads.iter().all(|r| r.2 == 16));
    assert_eq!(seen.lock().unwrap().iter().filter(|&&t| t == WRITE).count(), 3 * 35);
    assert!(!seen.lock().unwrap().contains(&FORMAT_TRACK));
}

#[test]
fn a_blank_disk_is_formatted_as_it_is_written() {
    let image = file("blank-from.dsk", &data());
    for volume in [0, 7] {
        let to = file("blank-to.dsk", &vec![0; 143_360]);
        let blank = (0..40).filter(|&t| volume == 0 || t == 20).collect();
        let (c, drives, _) = iie([Some(DiskII { blank, volume, ..drive(&to) }), None], None);
        let d = in_drive(&c, "s6d1");
        assert!(floppy::write_disk(&d, &image, true, true).unwrap());
        assert!(std::fs::read(&to).unwrap() == data());
        // The volume number is the disk's own, or DOS's usual one.
        let formatted = drives.lock().unwrap()[0].as_ref().unwrap().formatted.clone();
        let want: Vec<(u16, u8)> = if volume == 0 { (0..35).map(|t| (t, 254)).collect() } else { (20..35).map(|t| (t, 7)).collect() };
        assert_eq!(formatted, want);
    }
    let (c, _, seen) = iie([Some(DiskII { blank: (0..40).collect(), ..drive(&image) }), None], None);
    let out = path("blank-read.dsk");
    let _ = std::fs::remove_file(&out);
    assert_eq!(floppy::read_disk(&in_drive(&c, "s6d1"), &out, true).unwrap_err(), "S6D1: disk missing or unreadable");
    assert!(!out.exists() && seen.lock().unwrap().iter().filter(|&&t| t == READ).count() < 40);
}

/// A sector that can't be read is one of DOS 3.3's, and the only one that is lost.
#[test]
fn a_bad_sector_has_dos_33s_number() {
    let image = file("bad.dsk", &data());
    // Number 13 in the header is DOS 3.3's sector 1.
    let (c, _, _) = iie([Some(DiskII { bad_read: [(17, 13)].into(), ..drive(&image) }), None], None);
    let d = in_drive(&c, "s6d1");
    let out = path("bad-out.dsk");
    assert!(!floppy::read_disk(&d, &out, true).unwrap());
    let mut want = data();
    want[(17 * 16 + 1) * 256..][..256].fill(0);
    assert!(std::fs::read(&out).unwrap() == want);
    let e = d.read((17 * 16 + 1) * 256, 256).unwrap_err().to_string();
    assert!(e.starts_with("S6D1: track 17: sector 1 unreadable after "), "{e}");
}

#[test]
fn copies_between_two_drives() {
    let from = file("copy-from.dsk", &data());
    let to = file("copy-to.dsk", &vec![0; 143_360]);
    let blank = [3, 4].into();
    let (c, _, seen) = iie([Some(drive(&from)), Some(DiskII { blank, ..drive(&to) })], None);
    let (a, b) = (in_drive(&c, "s6d1"), in_drive(&c, "s6d2"));
    assert!(floppy::copy(&a, Some(&b), true, || Ok(())).unwrap());
    assert!(std::fs::read(&to).unwrap() == data());
    // Once one had to be formatted, the rest are formatted first. No data crossed USB.
    let count = |m: u8| seen.lock().unwrap().iter().filter(|&&t| t == m).count();
    assert_eq!((count(FORMAT_TRACK), count(crate::codes::COPY_TRACK), count(READ)), (32, 36, 0));
}

/// A Disk II doesn't report that its disk was changed.
#[test]
fn a_changed_disk_is_found_before_the_next_command() {
    let one = file("swap-one.dsk", &dos33_disk());
    let two = file("swap-two.dsk", &dos33_disk());
    run(&two, &["put", file("LOGO_0x2000.bin", &[9; 300]).to_str().unwrap(), "S6D1:"]).unwrap();
    let (c, drives, _) = iie([Some(drive(&one)), None], None);
    let mut s = Session::open_shell(in_drive(&c, "s6d1")).unwrap();
    s.start_at_first_volume();
    let get = command(&["get", "--yes", "LOGO", path("swap.out").to_str().unwrap()]);
    s.refresh().unwrap();
    assert_eq!(s.run(&get).unwrap_err(), "S6D1:LOGO: not found");
    drives.lock().unwrap()[0] = Some(drive(&two));
    s.refresh().unwrap();
    s.run(&get).unwrap();
    assert_eq!(std::fs::read(path("swap.out")).unwrap(), [9; 300]);
}

/// The disk is swapped at each WRITE of a `put` in turn. A track's sectors at most go to the new
/// disk.
#[test]
fn a_put_stops_when_the_disk_is_swapped() {
    let pc = file("NEW_0x2000.bin", &bytes(9000, 5));
    let p = |f: &PathBuf| f.to_str().unwrap().to_string();
    let blocks = |name: &str| [prodos_disk(name), vec![0; 143_360]].concat();
    for (extension, first, second, in_block_drive) in [
        ("dsk", dos33_disk(), dos33_disk(), false),
        ("po", prodos_disk("FIRST"), prodos_disk("SECOND"), false),
        ("hdv", blocks("FIRST"), blocks("SECOND"), true),
    ] {
        let name = if in_block_drive { "S7D1" } else { "S6D1" };
        let made = |label: &str, data: &[u8], size: usize| {
            let image = file(&format!("{label}.{extension}"), data);
            run(&image, &["put", &p(&file("KEPT_0x2000.bin", &bytes(size, 7))), "S6D1:"]).unwrap();
            std::fs::read(image).unwrap()
        };
        let (first, second) = (made("first", &first, 2000), made("second", &second, 7000));
        let mut stops = 0;
        for swap in 0.. {
            // The drive has its sectors in DOS 3.3's order.
            let in_drive_order = |data: &[u8]| if extension == "po" { image::apple_order(true).layout_order(data, SECTOR_SIZE) } else { data.to_vec() };
            let a = file(&format!("a.{extension}"), &in_drive_order(&first));
            let b = file(&format!("b.{extension}"), &in_drive_order(&second));
            let (sim_end, client_end) = sim::pair();
            let opened = |image: &Path| drive(image).disk;
            let disk_iis: DiskIIs = Arc::new(Mutex::new([Some(drive(&a)), None]));
            let block = Arc::new(Mutex::new(in_block_drive.then(|| Block { disk: opened(&a), removable: true, ..Block::default() })));
            let (drives, blocks, mut writes, new) = (disk_iis.clone(), block.clone(), 0, opened(&b));
            let mut new = Some(new);
            let cfg = Config {
                machine: "Apple IIe",
                max_data: 4096,
                disk_iis,
                block,
                script: Some(Box::new(move |r| {
                    // The simulator ends with the session. macOS has room for 511.
                    if r.message_type == BYE {
                        return vec![Action::Exit];
                    }
                    writes += (r.message_type == WRITE) as usize;
                    if writes == swap + 1
                        && let Some(new) = new.take()
                    {
                        match &mut *blocks.lock().unwrap() {
                            Some(b) => b.disk = new,
                            None => drives.lock().unwrap()[0].as_mut().unwrap().disk = new,
                        }
                    }
                    vec![]
                })),
                ..Config::default()
            };
            thread::spawn(move || Amiga::new(sim_end, cfg).run());
            let c = Connection::on(Box::new(client_end));
            c.session().unwrap();
            let mut s = Session::open(in_drive(&c, name)).unwrap();
            let r = s.run(&command(&["put", &p(&pc), &format!("{name}:")]));
            c.bye(Reason::Finished, "");
            if r.is_ok() {
                // There was no such WRITE.
                assert!(std::fs::read(&b).unwrap() == in_drive_order(&second), "{extension} {swap}");
                stops = swap;
                break;
            }
            assert_eq!(r.unwrap_err(), format!("{name}: disk swapped mid-command"), "{extension} {swap}");
            let after = std::fs::read(&b).unwrap();
            let changed = after.chunks(SECTOR_SIZE).zip(in_drive_order(&second).chunks(SECTOR_SIZE)).filter(|(a, b)| a != b).count();
            assert!(changed <= 16, "{extension} {swap}: {changed}");
        }
        assert!(stops > 3, "{extension}: {stops}");
    }
}

/// The code in a card's ROM can wait for its drive for ever.
#[test]
fn a_block_drive_that_never_answers() {
    let image = file("hang.dsk", &data());
    let disk = std::fs::File::open(file("hang.hdv", &vec![0; 1 << 20])).unwrap();
    let block = Block { disk: Some(disk), hangs_after: Some(1), ..Block::default() };
    let (c, _, _) = iie([Some(drive(&image)), None], Some(block));
    let d = in_drive(&c, "s7d1");
    let e = d.read(0, 512).unwrap_err().to_string();
    assert!(e.starts_with("S7D1: drive timeout after ") && e.ends_with(" ms\nReset the Apple IIe."), "{e}");
}

/// `format`, for a disk without a layout.
fn format_blocks(disk: &Arc<Disk>, o: crate::volume::Options, yes: bool) -> Result<bool, String> {
    let none = crate::fs::options::Own::<crate::fs::options::FormatHardDisk>::default();
    crate::fs::Dos::format_blocks(&DOS, disk, &o, &none, false, yes)
}

fn options<'a>(name: Option<&'a str>, fs: Option<floppy::Fs>) -> crate::volume::Options<'a> {
    crate::volume::Options { name, fs, ..Default::default() }
}

/// The disks these tests are on are the ones `format` writes, but for a ProDOS disk's date.
#[test]
fn format_writes_an_empty_disk() {
    let layout = apple::sixteen();
    for (name, fs) in [("format.dsk", Some(super::DOS33)), ("format.po", None)] {
        let image = path(name);
        let _ = std::fs::remove_file(&image);
        let o = options(fs.is_none().then_some("work"), fs);
        assert!(floppy::create_image(&image, &layout, o, true).unwrap());
        let mut got = std::fs::read(&image).unwrap();
        let want = if fs.is_some() { dos33_disk() } else { prodos_disk("WORK") };
        if fs.is_none() {
            got[2 * 512 + 4 + 0x18..][..4].fill(0);
        }
        assert!(got == want, "{name}");
        // A quick format of a disk with the other DOS, whose files it doesn't leave.
        let other = if fs.is_some() { None } else { Some(super::DOS33) };
        assert!(floppy::format(&disk(&image), Some(&image), options(None, other), true, true).unwrap());
        assert_eq!(dos_of(&disk(&image)).unwrap(), Some(if fs.is_some() { Dos::ProDos } else { Dos::Dos33 }));
    }
    let e = |fs, name, id| {
        let o = crate::volume::Options { name, fs, id, ..Default::default() };
        crate::volume::Volume::new(&layout, o).unwrap_err()
    };
    assert_eq!(e(Some(super::DOS33), Some("X"), None), "--name requires a ProDOS disk");
    assert_eq!(e(Some(crate::fs::ffs::OFS), None, None), "--fs ffs-intl and ofs require an Amiga disk");
    assert_eq!(e(None, None, Some("AB")), "--id requires a CBM DOS disk");
    assert_eq!(e(None, Some("MY DISK"), None), "--name: names can't contain spaces");
}

#[test]
fn format_and_test_floppy_in_a_drive() {
    for blank in [true, false] {
        let image = file("drive-format.dsk", &data());
        let tracks = || if blank { (0..40).collect() } else { Default::default() };
        let (c, drives, _) = iie([Some(DiskII { blank: tracks(), ..drive(&image) }), None], None);
        let d = in_drive(&c, "s6d1");
        assert!(floppy::format(&d, None, options(None, Some(super::DOS33)), false, true).unwrap());
        assert!(std::fs::read(&image).unwrap() == dos33_disk());
        assert!(floppy::test_floppy(&d, 2, options(Some("tested"), None), true).unwrap());
        assert_eq!(catalog(&image)[0], "/TESTED");
        // A track that can't be formatted is the only one that fails.
        drives.lock().unwrap()[0].as_mut().unwrap().bad_tracks = [30].into();
        assert!(!floppy::test_floppy(&d, 1, options(None, None), true).unwrap());
        let e = floppy::format(&d, None, options(None, None), false, true).unwrap_err();
        assert!(e.starts_with("S6D1: track 30: write failed after ") && e.ends_with("\nFormat failed. S6D1 partially erased."), "{e}");
    }
}

/// A 3.5 inch or hard disk in S7D1, whose image can be any of the three kinds.
#[test]
fn a_disk_of_blocks() {
    let floppy_image = file("blocks.dsk", &data());
    let disk_file = path("blocks-disk.hdv");
    let blocks = 5000u32;
    let bytes: Vec<u8> = (0..blocks).flat_map(|n| [n.to_le_bytes(); 128].concat()).collect();
    std::fs::write(&disk_file, &bytes).unwrap();
    let open = || {
        let f = std::fs::OpenOptions::new().read(true).write(true).open(&disk_file).unwrap();
        iie([Some(drive(&floppy_image)), None], Some(Block { disk: Some(f), ..Block::default() }))
    };
    let (c, _, seen) = open();
    let d = in_drive(&c, "s7d1");
    for name in ["blocks.po", "blocks.hdv", "blocks.2mg"] {
        let image = path(name);
        assert!(floppy::read_disk(&d, &image, true).unwrap());
        let read = std::fs::read(&image).unwrap();
        let start = if name.ends_with("2mg") { 64 } else { 0 };
        assert!(read[start..] == bytes, "{name}");
        std::fs::write(&disk_file, vec![0xEE; bytes.len()]).unwrap();
        assert!(floppy::write_disk(&d, &image, true, true).unwrap());
        assert!(std::fs::read(&disk_file).unwrap() == bytes, "{name}");
    }
    let e = |r: Result<bool, String>| r.unwrap_err();
    assert_eq!(e(floppy::read_disk(&d, &path("blocks.adf"), true)), format!("{}: .po, .hdv or .2mg file required for S7D1", path("blocks.adf").display()));
    let large = file("blocks-large.hdv", &vec![0; bytes.len() + 512]);
    assert_eq!(e(floppy::write_disk(&d, &large, true, false)), format!("{}: size must be a maximum of 2560000 bytes for S7D1", large.display()));
    // An image that is smaller leaves the rest.
    let small = file("blocks-small.po", &[7; 1024]);
    assert!(floppy::write_disk(&d, &small, true, true).unwrap());
    assert!(std::fs::read(&disk_file).unwrap()[1024..] == bytes[1024..]);

    assert_eq!(Session::open(d.clone()).err().unwrap(), "S7D1: unknown filesystem type");
    assert!(format_blocks(&d, options(Some("Hard.disk"), None), true).unwrap());
    let mut s = Session::open(d.clone()).unwrap();
    let pc = file("BIG_0x2000.bin", &[5; 60_000]);
    s.run(&command(&["put", pc.to_str().unwrap(), "S7D1:"])).unwrap();
    s.run(&command(&["mkdir", "HARD.DISK:SUB"])).unwrap();
    s.run(&command(&["cp", "S7D1:BIG", "S7D1:SUB"])).unwrap();
    let out = path("blocks.out");
    s.run(&command(&["get", "--yes", "S7D1:SUB/BIG", out.to_str().unwrap()])).unwrap();
    assert_eq!(std::fs::read(&out).unwrap(), [5; 60_000]);
    // Its 118 blocks follow each other, and 8 fit in a request.
    let mut s = Session::open(in_drive(&c, "s7d1")).unwrap();
    seen.lock().unwrap().clear();
    s.run(&command(&["get", "--yes", "S7D1:SUB/BIG", out.to_str().unwrap()])).unwrap();
    assert_eq!(std::fs::read(&out).unwrap(), [5; 60_000]);
    let reads = seen.lock().unwrap().iter().filter(|&&t| t == READ).count();
    assert!((15..=20).contains(&reads), "{reads}");
    // The same disk as each kind of file.
    for name in ["blocks.po", "blocks.hdv", "blocks.2mg"] {
        let image = path(name);
        assert!(floppy::read_disk(&d, &image, true).unwrap());
        assert_eq!(catalog(&image)[0], "/HARD.DISK");
        run(&image, &["rm", "S7D1:BIG"]).unwrap_err();
        run(&image, &["rm", "S6D1:BIG"]).unwrap();
    }
}

/// A II with 16 KB reads and writes one sector at a time.
#[test]
fn a_ii_with_little_memory() {
    let from = file("small-from.dsk", &data());
    let to = file("small-to.dsk", &vec![0; 143_360]);
    let blank = [5].into();
    let (c, drives, seen) = machine("Apple II", 256, [Some(drive(&from)), Some(DiskII { blank, ..drive(&to) })], None);
    let (a, b) = (in_drive(&c, "s6d1"), in_drive(&c, "s6d2"));
    let out = path("small.dsk");
    assert!(floppy::read_disk(&a, &out, true).unwrap());
    assert!(std::fs::read(&out).unwrap() == data());
    let first: Vec<u16> = drives.lock().unwrap()[0].as_ref().unwrap().reads[..16].iter().map(|r| r.1).collect();
    assert_eq!(first, [0, 9, 2, 11, 4, 13, 6, 15, 8, 1, 10, 3, 12, 5, 14, 7]);
    assert!(floppy::copy(&a, Some(&b), true, || Ok(())).unwrap());
    assert!(std::fs::read(&to).unwrap() == data());
    assert!(!seen.lock().unwrap().contains(&crate::codes::COPY_TRACK));
    // A file command reads only the sectors it uses.
    let one = file("small-files.dsk", &dos33_disk());
    let (c, drives, _) = machine("Apple II", 256, [Some(drive(&one)), None], None);
    let mut s = Session::open(in_drive(&c, "s6d1")).unwrap();
    let pc = file("LOGO_0x2000.bin", &[4; 3000]);
    s.run(&command(&["put", pc.to_str().unwrap(), "S6D1:"])).unwrap();
    s.run(&command(&["get", "--yes", "S6D1:LOGO", path("small.out").to_str().unwrap()])).unwrap();
    assert_eq!(std::fs::read(path("small.out")).unwrap(), [4; 3000]);
    assert!(drives.lock().unwrap()[0].as_ref().unwrap().reads.len() < 60);
}

/// An empty DOS 3.2 disk without DOS on it, whose map has a track's 13 sectors in the high
/// bits.
fn dos32_disk() -> Vec<u8> {
    let mut d = vec![0; 116_480];
    let vtoc = 17 * 13 * SECTOR_SIZE;
    d[vtoc + 1..vtoc + 7].copy_from_slice(&[17, 12, 2, 0, 0, 254]);
    d[vtoc + 0x27] = 122;
    d[vtoc + 0x30..vtoc + 0x38].copy_from_slice(&[18, 1, 0, 0, 35, 13, 0, 1]);
    for track in (1..35).filter(|&t| t != 17) {
        d[vtoc + 0x38 + track * 4..][..2].copy_from_slice(&[0xFF, 0xF8]);
    }
    for sector in 2..13 {
        d[vtoc + sector * SECTOR_SIZE + 1..][..2].copy_from_slice(&[17, sector as u8 - 1]);
    }
    d
}

/// A disk that DOS 3.2 formatted, whose free sectors have no data.
fn thirteen(image: &Path) -> DiskII {
    let no_data = (0..35).filter(|&t| t != 17).flat_map(|t| (0..13).map(move |s| (t, s))).collect();
    DiskII { thirteen: true, no_data, ..drive(image) }
}

/// Every sector of a 13-sector disk, all different.
fn data_13() -> Vec<u8> {
    data()[..116_480].to_vec()
}

#[test]
fn a_d13_file_has_dos_3_2s_files() {
    let image = path("files.d13");
    let _ = std::fs::remove_file(&image);
    let l = apple::thirteen();
    assert!(floppy::create_image(&image, &l, options(None, None), true).unwrap());
    assert!(std::fs::read(&image).unwrap() == dos32_disk());
    let e = |o| crate::volume::Volume::new(&l, o).unwrap_err();
    assert_eq!(e(options(None, Some(super::PRODOS))), "--fs prodos requires a 16-sector disk");
    assert_eq!(e(options(Some("X"), None)), "--name requires a ProDOS disk");
    let pc = file("LOGO_0x2000.bin", &[7; 5000]);
    run(&image, &["put", pc.to_str().unwrap(), "S6D1:"]).unwrap();
    assert_eq!(catalog(&image), ["DISK VOLUME 254", "", " B 021 LOGO"]);
    let back = path("back.bin");
    run(&image, &["get", "--yes", "S6D1:LOGO", back.to_str().unwrap()]).unwrap();
    assert_eq!(std::fs::read(&back).unwrap(), [7; 5000]);
    // DOS's order: from the last sector of the track after the catalog's.
    let d = std::fs::read(&image).unwrap();
    let vtoc = 17 * 13 * SECTOR_SIZE;
    assert_eq!(d[vtoc + 0x38 + 18 * 4..][..8], [0, 0, 0, 0, 0, 0xF8, 0, 0]);
    assert_eq!(d[vtoc + 12 * SECTOR_SIZE + 11..][..2], [18, 12]);
    run(&image, &["rm", "S6D1:LOGO"]).unwrap();
    assert_eq!(std::fs::read(&image).unwrap()[vtoc + 0x38..][..140], dos32_disk()[vtoc + 0x38..][..140]);
    assert_eq!(run(&image, &["mkdir", "S6D1:SUB"]).unwrap_err(), "S6D1:SUB: directories require a ProDOS disk");
}

#[test]
fn a_13_sector_disk_is_read_written_and_copied() {
    let from = file("from.d13", &data_13());
    let to = file("to.d13", &vec![0; 116_480]);
    let new = |a: DiskII, b: DiskII| iie([Some(a), Some(b)], None);
    let whole = |image: &Path| DiskII { thirteen: true, ..drive(image) };
    let (c, drives, seen) = new(whole(&from), whole(&to));
    let (a, b) = (in_drive(&c, "S6D1"), in_drive(&c, "S6D2"));
    let out = path("out.d13");
    assert!(floppy::read_disk(&a, &out, true).unwrap());
    assert!(std::fs::read(&out).unwrap() == data_13());
    assert!(drives.lock().unwrap()[0].as_ref().unwrap().reads.iter().all(|r| r.2 == 13));
    let wrong = path("out.dsk");
    assert_eq!(floppy::read_disk(&a, &wrong, true).unwrap_err(), format!("{}: .d13 file required for S6D1", wrong.display()));
    assert!(floppy::write_disk(&b, &out, true, true).unwrap());
    assert!(std::fs::read(&to).unwrap() == data_13());
    std::fs::write(&to, vec![0; 116_480]).unwrap();
    let no_swap = || -> Result<(), String> { panic!("no swap with two drives") };
    assert!(floppy::copy(&a, Some(&b), true, no_swap).unwrap());
    assert!(std::fs::read(&to).unwrap() == data_13());
    assert!(!seen.lock().unwrap().contains(&FORMAT_TRACK));
}

/// The disk's kind is detected when the head is at a track that isn't formatted.
#[test]
fn a_13_sector_disk_is_detected_from_any_track() {
    let image = file("any.d13", &data_13());
    let blank = [20, 34].into();
    let (c, drives, _) = iie([Some(DiskII { thirteen: true, blank, ..drive(&image) }), None], None);
    for head in [20, 34, 5] {
        drives.lock().unwrap()[0].as_mut().unwrap().head = head;
        let d = in_drive(&c, "S6D1");
        assert_eq!(d.layout().unwrap().kind, apple::THIRTEEN, "{head}");
        drives.lock().unwrap()[0].as_mut().unwrap().head = head;
        d.media().unwrap();
        assert_eq!(d.layout().unwrap().kind, apple::THIRTEEN, "{head}");
    }
}

/// A disk of one kind is formatted, a track at a time, for a copy of the other.
#[test]
fn the_kind_of_a_disk_changes_with_its_copy() {
    let (dsk, d13) = (file("kind.dsk", &data()), file("kind.d13", &data_13()));
    for (image, thirteen_before) in [(&dsk, true), (&d13, false)] {
        for by_copy in [false, true] {
            let want = std::fs::read(image).unwrap();
            let from = file("kind-from", &want);
            let to = file("kind-to", &vec![0; if thirteen_before { 116_480 } else { 143_360 }]);
            let (c, drives, _) = iie(
                [Some(DiskII { thirteen: !thirteen_before, ..drive(&from) }), Some(DiskII { thirteen: thirteen_before, ..drive(&to) })],
                None,
            );
            let (a, b) = (in_drive(&c, "S6D1"), in_drive(&c, "S6D2"));
            let no_swap = || -> Result<(), String> { panic!("no swap with two drives") };
            let r = if by_copy { floppy::copy(&a, Some(&b), true, no_swap) } else { floppy::write_disk(&b, image, true, true) };
            assert!(r.unwrap());
            assert!(std::fs::read(&to).unwrap() == want, "{thirteen_before} {by_copy}");
            assert_eq!(drives.lock().unwrap()[1].as_ref().unwrap().formatted.len(), 35);
        }
    }
    // `format` and `test-floppy` make a 16-sector disk.
    for test in [false, true] {
        let to = file("kind-format", &data_13());
        let (c, drives, _) = iie([Some(DiskII { thirteen: true, ..drive(&to) }), None], None);
        let d = in_drive(&c, "S6D1");
        let o = options(None, Some(super::DOS33));
        let r = if test { floppy::test_floppy(&d, 1, o, true) } else { floppy::format(&d, None, o, false, true) };
        assert!(r.unwrap());
        assert!(!drives.lock().unwrap()[0].as_ref().unwrap().thirteen);
        assert_eq!(catalog(&image_of(&to)), ["DISK VOLUME 254", ""], "{test}");
    }
}

/// The file with a DSK's extension.
fn image_of(file: &Path) -> PathBuf {
    let image = file.with_extension("dsk");
    std::fs::copy(file, &image).unwrap();
    image
}

fn may_be_unwritten_13(d: &Arc<Disk>) -> std::collections::HashSet<(u16, u16)> {
    let dev = Device::new(d.clone(), 0, d.size(), d.sector_size(), 0);
    dos33::may_have_no_data(dev).unwrap().unwrap()
}

/// A sector without data is zeros when the map has it free, and bad when it's in use.
#[test]
fn a_13_sector_disk_has_sectors_without_data() {
    let image = file("no-data.d13", &dos32_disk());
    let other = file("no-data-to", &vec![1; 143_360]);
    let (c, drives, _) = iie([Some(thirteen(&image)), Some(drive(&other))], None);
    let d = in_drive(&c, "S6D1");
    let out = path("no-data-out.d13");
    let set = |f: &dyn Fn(&mut DiskII)| f(drives.lock().unwrap()[0].as_mut().unwrap());
    let missing = || drives.lock().unwrap()[0].as_ref().unwrap().no_data.clone();
    let reads = |d: &Arc<Disk>, want: bool| {
        assert_eq!(floppy::read_disk(d, &out, true).unwrap(), want);
        assert!(std::fs::read(&out).unwrap() == std::fs::read(&image).unwrap());
    };
    // Tracks 1 to 34 are free, and DOS's own track 0 isn't.
    reads(&d, false);
    set(&|d| d.no_data.retain(|p| p.0 != 0));
    reads(&d, true);

    let pc = file("no-data-game_0x2000.bin", &[9; 20_000]);
    let line = command(&["put", pc.to_str().unwrap(), "S6D1:GAME"]);
    Session::open(d.clone()).unwrap().run(&line).unwrap();
    let left = missing();
    assert!(!left.contains(&(18, 12)) && left.len() < 455 - 13 - 12 - 79);
    let d = in_drive(&c, "S6D1");
    reads(&d, true);
    let to = in_drive(&c, "S6D2");
    let no_swap = || -> Result<(), String> { panic!("no swap with two drives") };
    assert!(floppy::copy(&d, Some(&to), true, no_swap).unwrap());
    assert!(std::fs::read(&other).unwrap() == std::fs::read(&image).unwrap());

    // A boot sector for a 16-sector controller isn't a sector without data.
    set(&|d| assert!(d.no_data.remove(&(30, 5)) && d.other_format.insert((30, 5))));
    reads(&d, false);
    assert!(!floppy::copy(&d, Some(&to), true, no_swap).unwrap());
    set(&|d| d.other_format.clear());

    // The sectors that DOS doesn't use on its tracks are allowed. One in a file is lost, and
    // one that fails in another way is bad even if it's free.
    let vtoc = 17 * 13 * SECTOR_SIZE;
    let mut dos = std::fs::read(&image).unwrap();
    dos[vtoc + 0x38 + 4..][..8].fill(0);
    set(&|d| d.no_data.retain(|p| p.0 > 2));
    // What INIT leaves, a disk whose DOS has a gap, one with the longer DOS of a master disk,
    // and a program with a loader of its own.
    for (table, unused) in [
        ([0x19, 0, 10, 0x9D, 0xE8, 0xB7], &[(2, 9), (2, 10), (2, 11), (2, 12)][..]),
        ([0x19, 9, 11, 0x9D, 0xE8, 0xB7], &[(0, 10), (2, 10), (2, 11), (2, 12)]),
        ([0x1B, 9, 10, 0x1B, 0xE8, 0x37], &[(2, 11), (2, 12)]),
        ([0x32, 0, 0, 8, 0xE8, 0x37], &[]),
    ] {
        dos[SECTOR_SIZE + 0xE0..][..6].copy_from_slice(&table);
        std::fs::write(&image, &dos).unwrap();
        for at in (10..39u16).map(|n| (n / 13, n % 13)) {
            set(&|d| _ = d.no_data.insert(at));
            let free = may_be_unwritten_13(&in_drive(&c, "S6D1"));
            assert_eq!(free.contains(&at), unused.contains(&at), "{table:?} {at:?}");
            set(&|d| _ = d.no_data.remove(&at));
        }
    }
    dos[SECTOR_SIZE + 0xE0..][..6].copy_from_slice(&[0x19, 0, 10, 0x9D, 0xE8, 0xB7]);
    std::fs::write(&image, &dos).unwrap();
    set(&|d| d.no_data.extend([(2, 9), (2, 10), (2, 11), (2, 12)]));
    reads(&in_drive(&c, "S6D1"), true);
    set(&|d| _ = d.no_data.insert((2, 8)));
    reads(&in_drive(&c, "S6D1"), false);
    set(&|d| _ = (d.no_data.remove(&(2, 8)), d.no_data.remove(&(30, 4)), d.bad_read.insert((30, 4))));
    reads(&in_drive(&c, "S6D1"), false);
    set(&|d| d.bad_read.clear());
    set(&|d| _ = d.no_data.insert((18, 11)));
    let d = in_drive(&c, "S6D1");
    assert!(!floppy::read_disk(&d, &out, true).unwrap());
    assert!(!floppy::copy(&d, Some(&to), true, no_swap).unwrap());
    let e = Session::open(d).unwrap().run(&command(&["get", "--yes", "S6D1:GAME", out.to_str().unwrap()])).unwrap_err();
    assert!(e.starts_with("S6D1: track 18: sector 11 "), "{e}");
    set(&|d| _ = d.no_data.remove(&(18, 11)));

    // With a map that has a file's sector free, or that can't be read, each one is bad.
    let mut damaged = std::fs::read(&image).unwrap();
    damaged[vtoc + 0x38 + 18 * 4] |= 0x40;
    let good = std::fs::read(&image).unwrap();
    std::fs::write(&image, &damaged).unwrap();
    reads(&in_drive(&c, "S6D1"), false);
    std::fs::write(&image, &good).unwrap();
    reads(&in_drive(&c, "S6D1"), true);
    set(&|d| _ = d.bad_read.insert((17, 0)));
    assert!(!floppy::read_disk(&in_drive(&c, "S6D1"), &out, true).unwrap());
}

/// A II with 16 KB asks for one sector at a time, every fifth number.
#[test]
fn a_ii_with_little_memory_reads_13_sectors() {
    let from = file("small.d13", &data_13());
    let (c, drives, _) = machine("Apple II", 256, [Some(DiskII { thirteen: true, ..drive(&from) }), None], None);
    let d = in_drive(&c, "S6D1");
    let out = path("small-out.d13");
    assert!(floppy::read_disk(&d, &out, true).unwrap());
    assert!(std::fs::read(&out).unwrap() == data_13());
    let order: Vec<u16> = drives.lock().unwrap()[0].as_ref().unwrap().reads.iter().filter(|r| r.0 == 5).map(|r| r.1).collect();
    assert_eq!(order, [0, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1]);
}

/// The files' track/sector lists loop, and `INTO`'s runs into `LOOP`'s data. A sector is freed
/// only when the last file that has it is deleted.
#[test]
fn deletes_dos_33_files_that_loop() {
    let image = file("loops.dsk", &dos33_disk());
    let free = || {
        let d = disk(&image);
        crate::fs::Filesystem::free_blocks(&mut dos33::open(Device::new(d.clone(), 0, d.size(), d.sector_size(), 0), 254).unwrap()).unwrap()
    };
    let empty = free();
    for name in ["loop.bin", "into.bin", "good.bin"] {
        let f = file(name, &[name.as_bytes()[0]; 1_000]);
        run(&image, &["put", "--address", "$300", f.to_str().unwrap(), "S6D1:"]).unwrap();
    }
    let used = empty - free();
    // A sector's place in the image, from DOS's number.
    let at = |t: u8, s: u8| {
        let s = if s == 0 || s == 15 { s } else { 15 - s };
        (t as usize * 16 + s as usize) * SECTOR_SIZE
    };
    let mut d = std::fs::read(&image).unwrap();
    let list_of = |d: &[u8], n: usize| {
        let catalog = at(d[at(17, 0) + 1], d[at(17, 0) + 2]);
        let e = catalog + 11 + n * 35;
        (d[e], d[e + 1])
    };
    let (looped, into) = (list_of(&d, 0), list_of(&d, 1));
    let own = [d[at(looped.0, looped.1) + 12], d[at(looped.0, looped.1) + 13]];
    d[at(looped.0, looped.1) + 1..][..2].copy_from_slice(&[looped.0, looped.1]);
    d[at(into.0, into.1) + 1..][..2].copy_from_slice(&[into.0, into.1]);
    d[at(into.0, into.1) + 12..][..2].copy_from_slice(&own);
    std::fs::write(&image, &d).unwrap();
    let before = free();
    let each = used / 3;
    run(&image, &["rm", "S6D1:LOOP"]).unwrap();
    // All but the data sector `INTO` has too.
    assert_eq!(free(), before + each - 1);
    run(&image, &["rm", "S6D1:INTO"]).unwrap();
    // Its own first data sector isn't in its list any more.
    assert_eq!(free(), empty - each - 1);
    run(&image, &["rm", "S6D1:GOOD"]).unwrap();
    assert_eq!(free(), empty - 1);
}

/// A file that loops is replaced by `put` and `mv`.
#[test]
fn replaces_dos_33_files_that_loop() {
    let image = file("replaces.dsk", &dos33_disk());
    let put = |name: &str| {
        let f = file(name, &[1; 1_000]);
        run(&image, &["put", "--address", "$300", f.to_str().unwrap(), "S6D1:"]).unwrap();
    };
    put("a.bin");
    put("b.bin");
    put("c.bin");
    let mut d = std::fs::read(&image).unwrap();
    // DOS's sector 15 of a track is the image's sector 15.
    let first = (17 * 16 + 15) * SECTOR_SIZE;
    for n in 0..2 {
        let (t, s) = (d[first + 11 + n * 35], d[first + 12 + n * 35]);
        let list = (t as usize * 16 + if s == 0 || s == 15 { s as usize } else { 15 - s as usize }) * SECTOR_SIZE;
        d[list + 1..][..2].copy_from_slice(&[t, s]);
    }
    std::fs::write(&image, &d).unwrap();
    let f = file("a.bin", &[2; 1_000]);
    run(&image, &["put", "--yes", "--address", "$300", f.to_str().unwrap(), "S6D1:"]).unwrap();
    run(&image, &["mv", "--yes", "S6D1:C", "S6D1:B"]).unwrap();
    assert_eq!(catalog(&image)[2..], [" B 005 A", " B 005 B"]);
}

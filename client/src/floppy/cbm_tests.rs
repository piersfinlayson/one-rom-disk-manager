//! The floppy commands on a simulated 1541.

use super::*;
use crate::backend::FileBackend;
use crate::codes::{BYE, COPY_TRACK, DRIVE_COMMAND, READ, READ_SET, WRITE, WRITE_SET};
use crate::files::{FileCommand, Session};
use crate::fs::ffs::tests::bytes;
use crate::pipe::{Connection, PipeBackend, Reason};
use crate::layout::commodore;
use super::tests::{alone, at_read_back, change_last_byte, verified};
use crate::sim::cbm::{self, Cbm};
use crate::sim::{self, Action, Amiga, Commodores, Config};
use clap::Parser;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{File, OpenOptions};
use std::path::PathBuf;
use std::sync::Mutex;
use std::thread;

const D64: usize = 174_848;
/// Track 18 sector 0 in a D64.
const HEADER: usize = 0x16500;

fn file(name: &str, data: &[u8]) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp");
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join(name);
    std::fs::write(&path, data).unwrap();
    path
}

fn open(path: &PathBuf) -> File {
    OpenOptions::new().read(true).write(true).open(path).unwrap()
}

/// A D64 of pseudo-random data with a header sector.
fn d64(seed: u32, name: &str, id: &[u8; 2]) -> Vec<u8> {
    let mut d = bytes(D64, seed);
    let h = &mut d[HEADER..HEADER + 256];
    h[..4].copy_from_slice(b"\x12\x01A\0");
    h[0x90..0xAB].fill(0xA0);
    h[0x90..0x90 + name.len()].copy_from_slice(name.as_bytes());
    h[0xA2..0xA4].copy_from_slice(id);
    d
}

/// Requests the simulator received, by MESSAGE_TYPE.
type Seen = Arc<Mutex<Vec<u8>>>;

struct Sim {
    drives: Commodores,
    seen: Seen,
}

impl Sim {
    fn count(&self, message_type: u8) -> usize {
        self.seen.lock().unwrap().iter().filter(|&&t| t == message_type).count()
    }

    fn commands(&self) -> Vec<String> {
        self.drives.lock().unwrap()[0].as_ref().unwrap().commands.clone()
    }

    fn drive<T>(&self, n: usize, f: impl FnOnce(&mut Cbm) -> T) -> T {
        f(self.drives.lock().unwrap()[n].as_mut().unwrap())
    }
}

/// Starts a C64 with drives 8 and up. `script` returns the faults for each
/// request.
fn start(
    drives: Vec<Cbm>,
    max_data: usize,
    mut script: impl FnMut(&sim::Request) -> Vec<Action> + Send + 'static,
) -> (Connection, Sim) {
    let (sim_end, client_end) = sim::pair();
    let commodores: Commodores = Arc::default();
    for (slot, d) in commodores.lock().unwrap().iter_mut().zip(drives) {
        *slot = Some(d);
    }
    let seen: Seen = Arc::default();
    let log = seen.clone();
    let cfg = Config {
        commodores: commodores.clone(),
        machine: "C64",
        max_data,
        max_entries: 1,
        // How long a request to a drive that hangs waits.
        wait_limit: std::time::Duration::from_millis(20),
        script: Some(Box::new(move |r| {
            log.lock().unwrap().push(r.message_type);
            script(r)
        })),
        ..Config::default()
    };
    thread::spawn(move || Amiga::new(sim_end, cfg).run());
    let sim = Sim {
        drives: commodores,
        seen,
    };
    (Connection::on(Box::new(client_end)), sim)
}

fn disk(b: PipeBackend) -> Arc<Disk> {
    Arc::new(Disk::new(Box::new(b)))
}

fn drive(path: &PathBuf) -> Cbm {
    Cbm {
        disk: Some(open(path)),
        ..Cbm::default()
    }
}

/// Drive 8, with `path` in it after `setup`.
fn one(path: &PathBuf, setup: impl FnOnce(&mut Cbm)) -> (Arc<Disk>, Sim) {
    one_with(path, 256, setup)
}

fn one_with(path: &PathBuf, max_data: usize, setup: impl FnOnce(&mut Cbm)) -> (Arc<Disk>, Sim) {
    let mut d = drive(path);
    setup(&mut d);
    let (c, sim) = start(vec![d], max_data, |_| vec![]);
    (disk(c.drive("8").unwrap()), sim)
}

fn two(a: Cbm, b: Cbm) -> (Arc<Disk>, Arc<Disk>, Sim) {
    let (c, sim) = start(vec![a, b], 256, |_| vec![]);
    let from = disk(c.drive("8").unwrap());
    let to = disk(c.drive("9").unwrap());
    (from, to, sim)
}

fn named(name: &str) -> Options<'_> {
    Options {
        name: Some(name),
        ..Options::default()
    }
}

fn no_swap() -> Result<(), String> {
    panic!("no swap with two drives")
}

fn sector(data: &[u8], n: usize) -> &[u8] {
    &data[n * 256..(n + 1) * 256]
}

#[test]
fn reads_a_disk_exactly() {
    let src = d64(1, "GAMES", b"G1");
    let path = file("cbm-read.d64", &src);
    let out = file("cbm-read-out.d64", b"");
    let (disk, sim) = one(&path, |_| {});
    assert!(read_disk(&disk, &out, true).unwrap());
    assert_eq!(std::fs::read(&out).unwrap(), src);
    // One request for each sector, in the steps of the layout.
    assert_eq!(sim.count(READ), 683);
    // I0 reads the header first.
    let reads = sim.drive(0, |d| d.reads.clone());
    assert_eq!(reads[..5], [(18, 0), (1, 0), (1, 6), (1, 12), (1, 18)]);
}

/// MAX_DATA of a C64.
const TRACKS_FIT: usize = 10240;

#[test]
fn whole_tracks_are_read_and_written_where_they_fit() {
    let (src, new) = (d64(2, "ORDER", b"OR"), d64(41, "NEW", b"NW"));
    let path = file("cbm-order.d64", &src);
    let image = file("cbm-order-new.d64", &new);
    let out = file("cbm-order-out.d64", b"");
    let (c, sim) = start(vec![drive(&path)], TRACKS_FIT, |_| vec![]);
    let disk = disk(c.drive("8").unwrap());
    assert!(read_disk(&disk, &out, true).unwrap());
    assert_eq!(std::fs::read(&out).unwrap(), src);
    assert_eq!(sim.count(READ), 35);
    assert!(write_disk(&disk, &image, true, false).unwrap());
    assert_eq!(std::fs::read(&path).unwrap(), new);
    assert_eq!(sim.count(WRITE), 35);
}

/// The Disk Manager ROM chooses the order of the sectors in a request, so when
/// one fails the client requests that track's sectors one at a time.
#[test]
fn a_bad_sector_in_a_whole_track() {
    let (old, new) = (d64(42, "OLD", b"OL"), d64(43, "NEW", b"NW"));
    let path = file("cbm-track-bad.d64", &old);
    let image = file("cbm-track-bad-new.d64", &new);
    let out = file("cbm-track-bad-out.d64", b"");
    let mut d = drive(&path);
    d.bad_read = [(1, 13), (35, 2)].into();
    d.bad_write = [(2, 5), (2, 20)].into();
    let (c, sim) = start(vec![d], TRACKS_FIT, |_| vec![]);
    let disk = disk(c.drive("8").unwrap());
    assert!(!read_disk(&disk, &out, true).unwrap());
    let got = std::fs::read(&out).unwrap();
    for n in 0..683 {
        let want = if [13, 668].contains(&n) { &[0; 256][..] } else { sector(&old, n) };
        assert_eq!(sector(&got, n), want, "sector {n} read");
    }
    assert_eq!(sim.count(READ), 35 + 21 + 17);
    assert!(!write_disk(&disk, &image, true, false).unwrap());
    let got = std::fs::read(&path).unwrap();
    for n in 0..683 {
        let want = if [26, 41].contains(&n) { &old } else { &new };
        assert_eq!(sector(&got, n), sector(want, n), "sector {n} written");
    }
    // The message has the sector that failed, which isn't the one after DONE.
    let e = disk.raw(|b| b.read(0, &mut [0; 21 * 256])).unwrap_err().to_string();
    assert!(e.starts_with("8: track 1: sector 13 unreadable after "), "{e}");
}

/// MAX_DATA of a ROM with the drive helper.
const SETS_OF_3: usize = 3 * 256;

/// A 1541 that the drive helper reads and writes, with READ_SET and WRITE_SET as given.
fn helper_drive(path: &PathBuf, read_set: bool, write_set: bool) -> Cbm {
    Cbm {
        cylinders: 35,
        read_set,
        write_set,
        ..drive(path)
    }
}

/// The sectors of a track don't fit in a request, so each request has a set of them that
/// aren't next to each other.
#[test]
fn a_disk_is_read_and_written_in_sets() {
    let (src, new) = (d64(60, "SETS", b"SE"), d64(61, "NEW", b"NW"));
    let path = file("cbm-sets.d64", &src);
    let image = file("cbm-sets-new.d64", &new);
    let out = file("cbm-sets-out.d64", b"");
    let (c, sim) = start(vec![helper_drive(&path, true, true)], SETS_OF_3, |_| vec![]);
    let disk = disk(c.drive("8").unwrap());
    assert!(read_disk(&disk, &out, true).unwrap());
    assert_eq!(std::fs::read(&out).unwrap(), src);
    // A set of one sector is a READ.
    assert_eq!(sim.count(READ_SET), 227);
    assert!(write_disk(&disk, &image, true, false).unwrap());
    assert_eq!(std::fs::read(&path).unwrap(), new);
    assert_eq!(sim.count(WRITE_SET), 227);
    // The requests that files use.
    let (reads, writes) = (sim.count(READ_SET), sim.count(WRITE_SET));
    let mut track = [0; 21 * 256];
    disk.raw(|b| b.read(0, &mut track)).unwrap();
    assert_eq!(track[..], new[..21 * 256]);
    let sectors: BTreeMap<u64, &[u8]> = src.chunks(256).take(21).enumerate().map(|(n, s)| (n as u64, s)).collect();
    disk.raw(|b| b.write_sectors(&sectors)).unwrap();
    assert_eq!(std::fs::read(&path).unwrap()[..21 * 256], src[..21 * 256]);
    assert_eq!((sim.count(READ_SET), sim.count(WRITE_SET)), (reads + 7, writes + 7));
}

#[test]
fn a_rom_without_both_set_requests_is_sent_neither() {
    let (src, new) = (d64(62, "NOSET", b"NS"), d64(63, "NEW", b"NW"));
    for (n, (read_set, write_set)) in [(false, false), (true, false), (false, true)].into_iter().enumerate() {
        let path = file(&format!("cbm-nosets-{n}.d64"), &src);
        let image = file(&format!("cbm-nosets-{n}-new.d64"), &new);
        let out = file(&format!("cbm-nosets-{n}-out.d64"), b"");
        let (c, sim) = start(vec![helper_drive(&path, read_set, write_set)], SETS_OF_3, |_| vec![]);
        let disk = disk(c.drive("8").unwrap());
        assert!(read_disk(&disk, &out, true).unwrap());
        assert_eq!(std::fs::read(&out).unwrap(), src);
        assert!(write_disk(&disk, &image, true, false).unwrap());
        assert_eq!(std::fs::read(&path).unwrap(), new);
        assert_eq!((sim.count(READ_SET), sim.count(WRITE_SET)), (0, 0), "{read_set} {write_set}");
    }
}

#[test]
fn a_failed_set_is_done_again_a_sector_at_a_time() {
    let (old, new) = (d64(64, "OLD", b"OL"), d64(65, "NEW", b"NW"));
    let path = file("cbm-sets-bad.d64", &old);
    let image = file("cbm-sets-bad-new.d64", &new);
    let out = file("cbm-sets-bad-out.d64", b"");
    let mut d = helper_drive(&path, true, true);
    d.bad_read = [(1, 13)].into();
    d.bad_write = [(2, 5)].into();
    let (c, sim) = start(vec![d], SETS_OF_3, |_| vec![]);
    let disk = disk(c.drive("8").unwrap());
    assert!(!read_disk(&disk, &out, true).unwrap());
    let got = std::fs::read(&out).unwrap();
    for n in 0..683 {
        let want = if n == 13 { &[0; 256][..] } else { sector(&old, n) };
        assert_eq!(sector(&got, n), want, "sector {n} read");
    }
    assert!(!write_disk(&disk, &image, true, false).unwrap());
    let got = std::fs::read(&path).unwrap();
    for n in 0..683 {
        let want = if n == 26 { &old } else { &new };
        assert_eq!(sector(&got, n), sector(want, n), "sector {n} written");
    }
    assert!(sim.count(READ_SET) > 0 && sim.count(WRITE_SET) > 0);
}

#[test]
fn a_track_that_fits_in_a_request_uses_no_sets() {
    let (src, new) = (d64(66, "FITS", b"FI"), d64(67, "NEW", b"NW"));
    let path = file("cbm-sets-fit.d64", &src);
    let image = file("cbm-sets-fit-new.d64", &new);
    let out = file("cbm-sets-fit-out.d64", b"");
    let (c, sim) = start(vec![helper_drive(&path, true, true)], TRACKS_FIT, |_| vec![]);
    let disk = disk(c.drive("8").unwrap());
    assert!(read_disk(&disk, &out, true).unwrap());
    assert_eq!(std::fs::read(&out).unwrap(), src);
    assert!(write_disk(&disk, &image, true, false).unwrap());
    assert_eq!(std::fs::read(&path).unwrap(), new);
    assert_eq!((sim.count(READ_SET), sim.count(WRITE_SET)), (0, 0));
}

#[test]
fn unreadable_sectors_are_zeros() {
    let src = d64(3, "BAD", b"BD");
    let path = file("cbm-bad.d64", &src);
    let out = file("cbm-bad-out.d64", b"");
    let (disk, _) = one(&path, |d| d.bad_read = [(1, 3), (35, 16)].into());
    assert!(!read_disk(&disk, &out, true).unwrap());
    let got = std::fs::read(&out).unwrap();
    for n in 0..683 {
        if [3, 682].contains(&n) {
            assert_eq!(sector(&got, n), [0; 256], "sector {n}");
        } else {
            assert_eq!(sector(&got, n), sector(&src, n), "sector {n}");
        }
    }
    let e = disk.raw(|b| b.read(3, &mut [0; 256])).unwrap_err().to_string();
    assert!(e.starts_with("8: track 1: sector 3 unreadable after "), "{e}");
    assert!(e.ends_with(": 23,READ ERROR,01,03"), "{e}");
}

/// A disk can be read when its directory track can't.
#[test]
fn reads_a_disk_with_a_damaged_directory() {
    let src = d64(40, "HURT", b"HT");
    let path = file("cbm-hurt.d64", &src);
    let out = file("cbm-hurt-out.d64", b"");
    let read = |setup: &dyn Fn(&mut Cbm), bad: std::ops::Range<usize>| {
        let (disk, _) = one(&path, setup);
        assert!(!read_disk(&disk, &out, true).unwrap());
        let got = std::fs::read(&out).unwrap();
        for n in 0..683 {
            let want = if bad.contains(&n) { &[0; 256][..] } else { sector(&src, n) };
            assert_eq!(sector(&got, n), want, "sector {n}");
        }
    };
    read(&|d| d.bad_read = [(18, 0)].into(), 357..358);
    read(&|d| d.blank_tracks = [18].into(), 357..376);
}

#[test]
fn a_disk_that_cannot_be_read() {
    let path = file("cbm-unformatted.d64", &d64(4, "X", b"XX"));
    let out = file("cbm-unformatted-out.d64", b"kept");
    let (disk, sim) = one(&path, |d| d.unformatted = true);
    let want = "8: disk missing or unreadable: 21,READ ERROR,18,00";
    assert_eq!(read_disk(&disk, &out, true).unwrap_err(), want);
    assert_eq!(std::fs::read(&out).unwrap(), b"kept");
    sim.drive(0, |d| d.insert(None));
    assert_eq!(read_disk(&disk, &out, true).unwrap_err(), want);
    for noise in [20, 27] {
        let (disk, sim) = one(&path, |d| (d.unformatted, d.noise) = (true, Some(noise)));
        assert_eq!(read_disk(&disk, &out, true).unwrap_err(), format!("8: disk missing or unreadable: {noise},READ ERROR,18,00"));
        assert_eq!(std::fs::read(&out).unwrap(), b"kept");
        assert!(sim.count(READ) < 10);
    }
}

#[test]
fn the_extension_must_be_the_disks() {
    let path = file("cbm-ext.d64", &d64(5, "EXT", b"EX"));
    let (disk, _) = one(&path, |_| {});
    for name in ["old.adf", "old.img", "old"] {
        let e = read_disk(&disk, Path::new(name), true).unwrap_err();
        assert_eq!(e, format!("{name}: .d64 file required for drive 8"));
        assert_eq!(write_disk(&disk, Path::new(name), true, false).unwrap_err(), e);
    }
    let short = file("cbm-short.d64", &[0; 196_608]);
    let e = write_disk(&disk, &short, true, false).unwrap_err();
    assert!(e.ends_with("cbm-short.d64: size must be 174848 or 175531 bytes"), "{e}");
}

#[test]
fn writes_a_disk() {
    let old = d64(6, "OLD", b"OL");
    let new = d64(7, "NEW", b"NW");
    let path = file("cbm-write.d64", &old);
    // A D64 with an error for each sector.
    let image = file("cbm-write-new.d64", &[&new[..], &[1; 683]].concat());
    let (disk, sim) = one(&path, |_| {});
    assert!(write_disk(&disk, &image, true, false).unwrap());
    assert_eq!(std::fs::read(&path).unwrap(), new);
    assert_eq!(sim.count(WRITE), 683);
    assert_eq!(sim.drive(0, |d| d.writes[..3].to_vec()), [(1, 0), (1, 6), (1, 12)]);
    assert!(!sim.commands().iter().any(|c| c.starts_with('N')), "{:?}", sim.commands());
}

/// A 1541 fails a write to a disk whose DOS version isn't its own.
#[test]
fn writes_over_and_from_a_disk_of_another_dos_version() {
    let mut old = d64(8, "OLD", b"OL");
    let mut new = d64(9, "NEW", b"NW");
    old[HEADER + 2] = 0x55;
    new[HEADER + 2] = 0x00;
    let path = file("cbm-version.d64", &old);
    let image = file("cbm-version-new.d64", &new);
    let (disk, sim) = one(&path, |_| {});
    assert!(write_disk(&disk, &image, true, false).unwrap());
    assert_eq!(std::fs::read(&path).unwrap(), new);
    assert_eq!(sim.count(WRITE), 684, "one WRITE repeated");
    assert_eq!(sim.commands().iter().filter(|c| c.starts_with("M-W")).count(), 1);
}

#[test]
fn formats_an_unformatted_disk_before_writing_it() {
    let new = d64(10, "NEW", b"NW");
    let path = file("cbm-write-unformatted.d64", &d64(11, "X", b"XX"));
    let image = file("cbm-write-unformatted-new.d64", &new);
    let (disk, sim) = one(&path, |d| d.unformatted = true);
    assert!(write_disk(&disk, &image, true, false).unwrap());
    assert_eq!(std::fs::read(&path).unwrap(), new);
    assert!(sim.commands().contains(&"N0:COPY,NW".to_string()), "{:?}", sim.commands());
}

#[test]
fn a_sector_that_cannot_be_written() {
    let old = d64(12, "OLD", b"OL");
    let new = d64(13, "NEW", b"NW");
    let path = file("cbm-badwrite.d64", &old);
    let image = file("cbm-badwrite-new.d64", &new);
    let (disk, _) = one(&path, |d| d.bad_write = [(2, 4), (2, 5)].into());
    assert!(!write_disk(&disk, &image, true, false).unwrap());
    let got = std::fs::read(&path).unwrap();
    for n in 0..683 {
        let want = if [25, 26].contains(&n) { &old } else { &new };
        assert_eq!(sector(&got, n), sector(want, n), "sector {n}");
    }
    let l = layout_of(&disk).unwrap();
    let track = l.track(2).unwrap();
    let r = write_track(&disk, track, &new[track.offset as usize..][..track.bytes()], &[]).unwrap();
    assert_eq!(r, Some(Unwritten::Sectors(vec![4, 5])));
}

#[test]
fn a_write_protected_disk_is_not_written() {
    let src = d64(14, "LOCKED", b"LK");
    let path = file("cbm-protected.d64", &src);
    let image = file("cbm-protected-new.d64", &d64(15, "NEW", b"NW"));
    let (disk, _) = one(&path, |d| d.write_protected = true);
    let want = "8: write-protected";
    assert_eq!(write_disk(&disk, &image, true, false).unwrap_err(), want);
    assert_eq!(test_floppy(&disk, 1, Options::default(), true).unwrap_err(), want);
    for quick in [false, true] {
        assert_eq!(format(&disk, None, Options::default(), quick, true).unwrap_err(), want);
    }
    // A disk protected after the check.
    let e = disk.raw(|b| b.write(0, &[0; 256])).unwrap_err();
    assert_eq!(Fault::of(&e), Some(Fault::WriteProtected));
    assert_eq!(std::fs::read(&path).unwrap(), src);
    let out = file("cbm-protected-out.d64", b"");
    assert!(read_disk(&disk, &out, true).unwrap());
}

#[test]
fn formats_a_disk() {
    let path = file("cbm-format.d64", &d64(16, "OLD", b"OL"));
    let (disk, sim) = one(&path, |d| d.unformatted = true);
    assert!(format(&disk, None, named("New disk"), false, true).unwrap());
    assert_eq!(volume::name(&disk).as_deref(), Some("NEW DISK"));
    let command = sim.commands().iter().find(|c| c.starts_with('N')).cloned().unwrap();
    assert_eq!((&command[..12], command.len()), ("N0:NEW DISK,", 14));
    let got = std::fs::read(&path).unwrap();
    assert_ne!(sector(&got, 0), sector(&d64(16, "OLD", b"OL"), 0));

    let e = format(&disk, None, named("a,b"), false, true).unwrap_err();
    assert_eq!(e, "--name: can't contain , * ? or =");
    let e = format(&disk, None, Options { fs: Some(crate::fs::ffs::OFS), ..Options::default() }, false, true).unwrap_err();
    assert_eq!(e, "--fs requires an Amiga disk");
}

#[test]
fn a_quick_format_keeps_the_sectors() {
    let old = d64(17, "OLD", b"OL");
    let path = file("cbm-quick.d64", &old);
    let (disk, sim) = one(&path, |_| {});
    assert!(format(&disk, None, Options::default(), true, true).unwrap());
    assert!(sim.commands().contains(&"N0:EMPTY".to_string()), "{:?}", sim.commands());
    let got = std::fs::read(&path).unwrap();
    assert_eq!(&got[HEADER + 0xA2..HEADER + 0xA4], b"OL");
    assert_eq!(sector(&got, 0), sector(&old, 0));
    assert_eq!(sector(&got, 682), sector(&old, 682));
}

/// A 1541 fails a quick format of a disk whose DOS version isn't its own, and
/// changing the version it compares doesn't change that.
#[test]
fn a_quick_format_of_a_disk_of_another_dos_version() {
    let mut old = d64(18, "OLD", b"OL");
    old[HEADER + 2] = 0x55;
    let path = file("cbm-quick-version.d64", &old);
    let (disk, _) = one(&path, |_| {});
    assert!(format(&disk, None, named("ok"), true, true).unwrap());
    let got = std::fs::read(&path).unwrap();
    assert_eq!(got[HEADER + 2], b'A');
    assert_eq!(volume::name(&disk).as_deref(), Some("OK"));
}

#[test]
fn a_failed_format_says_so() {
    let path = file("cbm-format-fail.d64", &d64(19, "OLD", b"OL"));
    let (disk, _) = one(&path, |d| d.bad_format = true);
    let e = format(&disk, None, Options::default(), false, true).unwrap_err();
    assert_eq!(e, "8: 21,READ ERROR,00,00\nFormat failed. Drive 8 may be partially erased.");
    let e = test_floppy(&disk, 1, Options::default(), true).unwrap_err();
    assert_eq!(e, "8: 21,READ ERROR,00,00\nTest failed. Drive 8 may be partially erased.");
}

#[test]
fn a_quick_format_requires_a_formatted_disk() {
    let path = file("cbm-quick-unformatted.d64", &d64(20, "OLD", b"OL"));
    let (disk, _) = one(&path, |d| d.unformatted = true);
    let e = format(&disk, None, Options::default(), true, true).unwrap_err();
    assert_eq!(e, "8: 21,READ ERROR,18,00\nFormat failed. Drive 8 may be partially erased.");
}

#[test]
fn a_disk_that_passes_gets_a_directory() {
    let path = file("cbm-test.d64", &d64(22, "OLD", b"OL"));
    let (disk, sim) = one(&path, |d| d.unformatted = true);
    assert!(test_floppy(&disk, 2, named("Tested"), true).unwrap());
    let got = std::fs::read(&path).unwrap();
    // Every sector of a track has the pattern of the last pass.
    let p = pattern(0, 35, 1);
    let want = sim::random_pattern(p.seed, p.mask, 256);
    for n in 0..21 {
        assert_eq!(sector(&got, n), want, "sector {n}");
    }
    assert_eq!(volume::name(&disk).as_deref(), Some("TESTED"));
    assert_eq!(sim.count(READ) + sim.count(WRITE), 2, "the header, written then read for its name");
}

#[test]
fn a_test_finds_bad_sectors() {
    let path = file("cbm-test-bad.d64", &d64(23, "OLD", b"OL"));
    let (disk, _) = one(&path, |d| {
        d.bad_write = [(2, 4)].into();
        d.bad_read = [(17, 5), (17, 6)].into();
    });
    disk.media().unwrap();
    let l = layout_of(&disk).unwrap();
    let t = test_tracks(&disk, &l, 1, Findings::new(), &Skipped::default(), &mut Status { tty: false, width: 0 });
    t.result.unwrap();
    assert_eq!(
        report("8", &l, &t.found),
        [
            "8: failed",
            "Track 2: sector 4 write failed (pass 1)",
            "Track 17: sectors 5, 6 unreadable (pass 1)",
        ]
    );
    assert!(!test_floppy(&disk, 1, Options::default(), true).unwrap());
}

#[test]
fn copies_between_two_drives() {
    let src = d64(24, "SOURCE", b"SC");
    let a = file("cbm-copy-a.d64", &src);
    let b = file("cbm-copy-b.d64", &d64(25, "DEST", b"DS"));
    let (from, to, sim) = two(drive(&a), drive(&b));
    assert!(copy(&from, Some(&to), true, no_swap).unwrap());
    assert_eq!(std::fs::read(&b).unwrap(), src);
    assert_eq!((sim.count(COPY_TRACK), sim.count(READ), sim.count(WRITE)), (35, 0, 0));
}

#[test]
fn copies_past_bad_sectors() {
    let src = d64(26, "SOURCE", b"SC");
    let old = d64(27, "DEST", b"DS");
    let a = file("cbm-copybad-a.d64", &src);
    let b = file("cbm-copybad-b.d64", &old);
    let mut from = drive(&a);
    from.bad_read = [(1, 3)].into();
    let mut to = drive(&b);
    to.bad_write = [(35, 16)].into();
    let (from, to, _) = two(from, to);
    assert!(!copy(&from, Some(&to), true, no_swap).unwrap());
    let got = std::fs::read(&b).unwrap();
    assert_eq!(sector(&got, 3), [0; 256]);
    assert_eq!(sector(&got, 682), sector(&old, 682));
    assert_eq!(sector(&got, 681), sector(&src, 681));
}

#[test]
fn copies_to_an_unformatted_disk_and_one_of_another_dos_version() {
    let src = d64(28, "SOURCE", b"SC");
    let a = file("cbm-copyto-a.d64", &src);
    let mut other = d64(29, "DEST", b"DS");
    other[HEADER + 2] = 0x55;
    for (name, unformatted) in [("cbm-copyto-b.d64", true), ("cbm-copyto-c.d64", false)] {
        let b = file(name, &other);
        let mut to = drive(&b);
        to.unformatted = unformatted;
        let (from, to, sim) = two(drive(&a), to);
        assert!(copy(&from, Some(&to), true, no_swap).unwrap());
        assert_eq!(std::fs::read(&b).unwrap(), src, "{name}");
        let formats = sim.drive(1, |d| d.commands.iter().filter(|c| c.as_str() == "N0:COPY,SC").count());
        assert_eq!(formats, unformatted as usize);
    }
}

/// A drive that stops answering ends the job at once, since each request would wait for
/// it. The error includes how to recover.
#[test]
fn a_job_ends_when_its_drive_hangs() {
    type Job = fn(&Connection, &PathBuf) -> Result<bool, String>;
    let image = d64(34, "IMAGE", b"IM");
    let from = file("cbm-hung-image.d64", &image);
    let jobs: [(&str, Job, usize, &str); 7] = [
        ("read", |c, _| read_disk(&opened(c, "8"), &out_of("cbm-hung-out"), true), 60, ""),
        ("write", |c, f| write_disk(&opened(c, "8"), f, true, false), 60, "Drive 8 partially written.\n"),
        ("format", |c, _| format(&opened(c, "8"), None, named("New"), false, true).map(|_| true), 4, "Format failed. Drive 8 may be partially erased.\n"),
        ("test", |c, _| test_floppy(&opened(c, "8"), 1, named("New"), true), 60, "Test failed. Drive 8 may be partially erased.\n"),
        ("copy", |c, _| copied(c, "8", "9"), 12, "Drive 9 partially written.\n"),
        ("copy in one drive", |c, _| copy(&opened(c, "8"), None, true, || Ok(())), 60, ""),
        ("verify", |c, f| {
            let d = opened(c, "8");
            verify_disk(&d, &commodore::d1541(), &std::fs::read(f).unwrap(), &Skipped::default())
        }, 60, ""),
    ];
    for (name, job, answers, state) in jobs {
        let a = file("cbm-hung-a.d64", &d64(35, "A", b"AA"));
        let b = file("cbm-hung-b.d64", &d64(36, "B", b"BB"));
        let hung = Cbm { hangs_after: Some(answers), ..drive(&a) };
        let (c, sim) = start(vec![hung, drive(&b)], 256, |_| vec![]);
        c.session().unwrap();
        let e = job(&c, &from).unwrap_err();
        let (first, rest) = e.split_once('\n').unwrap();
        assert!(first.starts_with("8: drive timeout after ") && first.ends_with(" ms"), "{name}: {e}");
        let drives = if name == "copy" { "drives 8 and 9" } else { "drive 8" };
        assert_eq!(rest, format!("{state}Turn {drives} off and on."), "{name}");
        c.bye(crate::pipe::Reason::Error, &e);
        assert_eq!(sim.drive(0, |d: &mut Cbm| d.waits), 1, "{name}: nothing is sent to the drive after it");
        assert!(!out_of("cbm-hung-out").exists(), "{name}");
    }
}

/// The type of a READ or a WRITE, its track, its first sector and how many.
type Sent = (u8, u16, u16, u32);

/// A machine with room for 3 sectors, as a VIC-20 with 8K has, is asked for 3 at a time when the
/// Disk Manager ROM's own code is in the drive. It uses that code only for as many as fit. The
/// drive's DOS is slow with neighbouring sectors, so it gets one at a time.
#[test]
fn a_machine_with_little_memory_gets_as_many_sectors_as_fit() {
    let image = d64(48, "SMALL", b"SM");
    let from = file("cbm-small-image.d64", &image);
    for own_code in [true, false] {
        let a = file("cbm-small-a.d64", &d64(49, "A", b"AA"));
        let b = file("cbm-small-b.d64", &image);
        let helped = |path| Cbm { cylinders: 40 * own_code as u16, formats_tracks: own_code, ..drive(path) };
        let sent: Arc<Mutex<Vec<Sent>>> = Arc::default();
        let log = sent.clone();
        let (c, _) = start(vec![helped(&a), helped(&b)], 768, move |r| {
            if matches!(r.message_type, READ | WRITE) {
                let word = |at: usize| u16::from_be_bytes([r.payload[at], r.payload[at + 1]]);
                log.lock().unwrap().push((r.message_type, word(8), word(12), word(6) as u32));
            }
            vec![]
        });
        let track_17 = |message_type, what: &str| {
            let sent = std::mem::take(&mut *sent.lock().unwrap());
            let of: Vec<(u16, u32)> = sent.iter().filter(|r| (r.0, r.1) == (message_type, 17)).map(|r| (r.2, r.3)).collect();
            let want: Vec<(u16, u32)> = match own_code {
                true => (0..21).step_by(3).map(|s| (s, 3)).collect(),
                false => [0, 6, 12, 18, 3, 9, 15].iter().flat_map(|s| [(*s, 1)]).collect(),
            };
            assert_eq!(of[..want.len()], want, "{own_code} {what}");
            assert_eq!(of.iter().map(|r| r.1).sum::<u32>() % 21, 0, "{own_code} {what}: every sector");
            of.len()
        };
        c.session().unwrap();
        let out = out_of("cbm-small-out");
        assert!(read_disk(&opened(&c, "9"), &out, true).unwrap());
        assert!(std::fs::read(&out).unwrap() == image);
        assert_eq!(track_17(READ, "read-disk"), if own_code { 7 } else { 21 });
        assert!(write_disk(&opened(&c, "8"), &from, true, false).unwrap());
        assert!(std::fs::read(&a).unwrap() == image);
        track_17(WRITE, "write-disk");
        assert!(write_disk(&opened(&c, "8"), &from, true, true).unwrap());
        track_17(READ, "write-disk --verify");
        std::fs::write(&a, d64(50, "A", b"AA")).unwrap();
        let swap = || {
            std::fs::write(&a, d64(51, "OTHER", b"OT")).unwrap();
            Ok(())
        };
        assert!(copy(&opened(&c, "8"), None, true, swap).unwrap());
        track_17(READ, "copy-floppy in one drive");
    }
}

/// A file's sectors are read a track at a time when the Disk Manager ROM's own code is in the
/// drive, and once. A track with a bad sector is tried once, and then only the file's sectors.
#[test]
fn a_file_is_read_a_track_at_a_time() {
    let path = file("cbm-tracks.d64", &vec![0; D64]);
    let image: Arc<Disk> = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
    assert!(format(&image, Some(&path), named("FILES"), false, true).unwrap());
    let pc = file("cbm-tracks.prg", &bytes(100 * 254, 52));
    let out = pc.with_file_name("cbm-tracks-out.prg");
    let run = |s: &mut Session, line: String| s.run(&Line::try_parse_from(line.split(' ')).unwrap().command);
    run(&mut Session::open(image).unwrap(), format!("put {} 8:ONE", pc.display())).unwrap();
    // The file's sectors, from the drive's DOS, which reads one at a time.
    let mut on_disk: Vec<(u16, u16)> = Vec::new();
    for (own_code, has_bad) in [(false, false), (true, false), (true, true)] {
        let sent: Arc<Mutex<Vec<Sent>>> = Arc::default();
        let log = sent.clone();
        // A sector on the last of the file's tracks that isn't the file's.
        let last = on_disk.last().map_or(0, |p| p.0);
        let bad = (0..21).find(|&s| !on_disk.contains(&(last, s))).unwrap();
        let bad_read = if has_bad { [(last as u8, bad as u8)].into() } else { Default::default() };
        let d = Cbm { cylinders: 35 * own_code as u16, formats_tracks: own_code, bad_read, ..drive(&path) };
        let (c, _) = start(vec![d], 8192, move |r| {
            if r.message_type == READ {
                let word = |at: usize| u16::from_be_bytes([r.payload[at], r.payload[at + 1]]);
                log.lock().unwrap().push((READ, word(8), word(12), word(6) as u32));
            }
            vec![]
        });
        c.session().unwrap();
        let mut s = Session::open(opened(&c, "8")).unwrap();
        run(&mut s, format!("get 8:ONE {} --yes", out.display())).unwrap();
        assert!(std::fs::read(&out).unwrap() == bytes(100 * 254, 52));
        let sent = std::mem::take(&mut *sent.lock().unwrap());
        if !own_code {
            assert!(sent.iter().all(|r| r.3 == 1));
            on_disk = sent.iter().map(|r| (r.1, r.2)).collect();
            continue;
        }
        let (whole, single): (Vec<Sent>, Vec<Sent>) = sent.into_iter().partition(|r| r.3 > 1);
        let mut tracks: Vec<u16> = whole.iter().map(|r| r.1).collect();
        assert_eq!(tracks.len(), 5, "the file's, and not the directory's: {whole:?}");
        tracks.dedup();
        assert_eq!(tracks.len(), 5, "each once: {whole:?}");
        let want = if has_bad { on_disk.iter().filter(|p| p.0 == last).count() } else { 0 };
        assert_eq!(single.iter().filter(|r| r.1 != 18).count(), want, "{single:?}");
    }
}

/// A new file's sectors on a track are written in one request where they are next to each other,
/// then the map, then the directory. The disk is the same as an image file that has the same
/// file put on it.
#[test]
fn a_file_is_written_a_track_at_a_time() {
    let empty = file("cbm-put-empty.d64", &vec![0; D64]);
    let image: Arc<Disk> = Arc::new(Disk::new(Box::new(FileBackend::open(&empty).unwrap())));
    assert!(format(&image, Some(&empty), named("FILES"), false, true).unwrap());
    let pc = file("cbm-put.prg", &bytes(100 * 254, 53));
    let run = |s: &mut Session, line: String| s.run(&Line::try_parse_from(line.split(' ')).unwrap().command);
    let put = format!("put {} 8:ONE", pc.display());
    let want = file("cbm-put-want.d64", &std::fs::read(&empty).unwrap());
    run(&mut Session::open(Arc::new(Disk::new(Box::new(FileBackend::open(&want).unwrap())))).unwrap(), put.clone()).unwrap();
    for (own_code, max_data) in [(true, TRACKS_FIT), (false, TRACKS_FIT), (false, 256)] {
        let path = file("cbm-put.d64", &std::fs::read(&empty).unwrap());
        let sent: Arc<Mutex<Vec<Sent>>> = Arc::default();
        let log = sent.clone();
        let d = Cbm { cylinders: 35 * own_code as u16, formats_tracks: own_code, ..drive(&path) };
        let (c, sim) = start(vec![d], max_data, move |r| {
            if r.message_type == WRITE {
                let word = |at: usize| u16::from_be_bytes([r.payload[at], r.payload[at + 1]]);
                log.lock().unwrap().push((WRITE, word(8), word(12), word(6) as u32));
            }
            vec![]
        });
        c.session().unwrap();
        run(&mut Session::open(opened(&c, "8")).unwrap(), put.clone()).unwrap();
        assert!(std::fs::read(&path).unwrap() == std::fs::read(&want).unwrap());
        let about = format!("{own_code} {max_data}");
        let mut writes = sim.drive(0, |d| d.writes.clone());
        assert_eq!(writes.len(), 102, "{about}");
        assert_eq!(writes[100..], [(18, 0), (18, 1)], "{about}");
        writes.sort();
        writes.dedup();
        assert_eq!(writes.len(), 102, "{about}: each once");
        let sent = std::mem::take(&mut *sent.lock().unwrap());
        let whole = sent.iter().filter(|r| r.3 == 21).count();
        match (own_code, max_data) {
            (_, 256) => assert_eq!((whole, sent.len()), (0, 102)),
            // The last track has 16 of the file's sectors, which the drive's DOS gets one by one.
            (false, _) => assert_eq!((whole, sent.len()), (4, 4 + 16 + 2)),
            (true, _) => {
                assert_eq!(whole, 4);
                let last: Vec<(u16, u32)> = sent[4..sent.len() - 2].iter().map(|r| (r.2, r.3)).collect();
                assert_eq!(last.iter().map(|r| r.1).sum::<u32>(), 16);
                assert!(last.len() < 16, "{last:?}");
            }
        }
    }
}

/// The sectors of a file on a D81, from its first.
fn chain_81(image: &[u8], start: (u8, u8)) -> Vec<(u8, u8)> {
    let next = |&(t, s): &(u8, u8)| {
        let at = ((t as usize - 1) * 40 + s as usize) * 256;
        (image[at] != 0).then_some((image[at], image[at + 1]))
    };
    std::iter::successors(Some(start), next).collect()
}

/// `validate` reads the sectors that the map has marked used, each once, and those of a track
/// together.
#[test]
fn validate_reads_whole_tracks() {
    let path = file("cbm-valid-runs.d81", &vec![0; cbm::D81 as usize]);
    let image: Arc<Disk> = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
    assert!(format(&image, Some(&path), named("RUNS"), false, true).unwrap());
    let run = |s: &mut Session, line: String| s.run(&Line::try_parse_from(line.split(' ')).unwrap().command);
    let mut s = Session::open(image).unwrap();
    let put = |s: &mut Session, name: &str, blocks: usize| {
        let pc = file("cbm-valid-runs.prg", &bytes(blocks * 254, blocks as u32));
        run(s, format!("put {} 8:{name}", pc.display())).unwrap();
    };
    put(&mut s, "LONG", 100);
    put(&mut s, "GONE", 12);
    put(&mut s, "NEXT", 9);
    run(&mut s, "rm 8:GONE".into()).unwrap();
    put(&mut s, "SPLIT", 25);
    drop(s);
    let data = std::fs::read(&path).unwrap();
    let start = |n: usize| (data[0x61800 + 3 * 256 + n * 32 + 3], data[0x61800 + 3 * 256 + n * 32 + 4]);
    let (long, split, next) = (chain_81(&data, start(0)), chain_81(&data, start(1)), chain_81(&data, start(2)));
    assert_eq!((long.len(), split.len(), next.len()), (100, 25, 9));

    let (disk, sim) = model(&path, cbm::D1581);
    let mut s = Session::open(disk).unwrap();
    let (before, first) = (sim.count(READ), sim.drive(0, |d| d.reads.len()));
    run(&mut s, "validate".into()).unwrap();
    assert!(std::fs::read(&path).unwrap() == data);
    // The header, the map and the directory one by one, and then the four tracks with files.
    assert_eq!(sim.count(READ) - before, 4 + 4);
    let mut read = sim.drive(0, |d| d.reads[first..].to_vec());
    read.sort();
    let mut want: Vec<_> = [&[(40, 0), (40, 1), (40, 2), (40, 3)], &long[..], &split, &next].concat();
    want.sort();
    assert_eq!(read, want);

    // The error is that of the sector, and nothing is changed.
    let (t, n) = next[3];
    let (disk, _) = one_with(&path, TRACKS_FIT, |d| {
        d.model = cbm::D1581;
        d.bad_read = [(t, n)].into();
    });
    let e = run(&mut Session::open(disk).unwrap(), "validate".into()).unwrap_err();
    assert!(e.starts_with(&format!("8: track {t}: sector {n} unreadable after ")), "{e}");
    assert!(std::fs::read(&path).unwrap() == data);

    // A map that has every sector used doesn't show where the files are.
    let mut full = data.clone();
    for map in [0x61800 + 256, 0x61800 + 512] {
        (0..40).filter(|t| map != 0x61800 + 256 || *t != 39).for_each(|t| full[map + 16 + t * 6..][..6].fill(0));
    }
    std::fs::write(&path, &full).unwrap();
    let (disk, sim) = model(&path, cbm::D1581);
    let mut s = Session::open(disk).unwrap();
    let first = sim.drive(0, |d| d.reads.len());
    run(&mut s, "validate".into()).unwrap();
    assert!(std::fs::read(&path).unwrap() == data);
    let read = sim.drive(0, |d| d.reads.len()) - first;
    // Before it writes it reads one again, to find whether the disk was swapped.
    assert_eq!(read, 4 + 134 + 1);

    // With room for one sector there are no runs.
    let (disk, sim) = one_with(&path, 256, |d| d.model = cbm::D1581);
    let mut s = Session::open(disk).unwrap();
    let before = sim.count(READ);
    run(&mut s, "validate".into()).unwrap();
    assert_eq!(sim.count(READ) - before, 4 + 134);
}

/// Files that a pattern selects are deleted with one write of the directory and one of the map,
/// after every read.
#[test]
fn files_are_deleted_together() {
    let path = file("cbm-rm.d64", &vec![0; D64]);
    let image: Arc<Disk> = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
    assert!(format(&image, Some(&path), named("FILES"), false, true).unwrap());
    let run = |s: &mut Session, line: String| s.run(&Line::try_parse_from(line.split(' ')).unwrap().command);
    let mut s = Session::open(image).unwrap();
    let pc = file("cbm-rm.prg", &bytes(30 * 254, 3));
    for name in ["AA", "KEPT", "AB", "AC"] {
        run(&mut s, format!("put {} 8:{name}", pc.display())).unwrap();
    }
    drop(s);
    let d = Cbm { cylinders: 35, formats_tracks: true, ..drive(&path) };
    let (c, sim) = start(vec![d], TRACKS_FIT, |_| vec![]);
    c.session().unwrap();
    let mut s = Session::open(opened(&c, "8")).unwrap();
    run(&mut s, "rm --yes 8:A*".into()).unwrap();
    assert_eq!(sim.drive(0, |d| d.writes.clone()), [(18, 1), (18, 0)]);
    let seen = sim.seen.lock().unwrap().clone();
    let first = seen.iter().position(|&t| t == WRITE).unwrap();
    // Nothing that has the ROM send its own code to the drive again.
    assert!(!seen[first..].iter().any(|t| [READ, DRIVE_COMMAND].contains(t)), "{seen:?}");
    let out = pc.with_file_name("cbm-rm-out.prg");
    run(&mut s, format!("get --yes 8:KEPT {}", out.display())).unwrap();
    assert!(std::fs::read(&out).unwrap() == bytes(30 * 254, 3));
    assert!(run(&mut s, format!("get --yes 8:AB {}", out.display())).unwrap_err().ends_with("not found"));
}

/// The drive stops at each request in turn, or can't write a sector. The other files are the
/// same, and the file that was being replaced is the old one or the new one.
#[test]
fn a_put_that_stops_keeps_every_file() {
    let old = file("cbm-stops-old.d64", &vec![0; D64]);
    let on_image = |path: &PathBuf| Arc::new(Disk::new(Box::new(FileBackend::open(path).unwrap())));
    assert!(format(&on_image(&old), Some(&old), named("FILES"), false, true).unwrap());
    let run = |s: &mut Session, line: String| s.run(&Line::try_parse_from(line.split(' ')).unwrap().command);
    let mut s = Session::open(on_image(&old)).unwrap();
    for (n, name) in ["GONE", "KEPT", "ONE"].iter().enumerate() {
        let pc = file("cbm-stops-put.prg", &bytes(12 * 254, n as u32));
        run(&mut s, format!("put {} 8:{name}", pc.display())).unwrap();
    }
    run(&mut s, "rm 8:GONE".into()).unwrap();
    drop(s);
    let new = bytes(40 * 254, 9);
    let pc = file("cbm-stops-new.prg", &new);
    let out = pc.with_file_name("cbm-stops-out.prg");
    let mut requests = 0;
    for stop in 0.. {
        let path = file("cbm-stops.d64", &std::fs::read(&old).unwrap());
        let d = Cbm { cylinders: 35, formats_tracks: true, ..drive(&path) };
        let (mut writes, seen) = (0, Arc::new(Mutex::new(0)));
        let count = seen.clone();
        let (c, _) = start(vec![d], TRACKS_FIT, move |r| {
            let stops = r.message_type == WRITE && writes == stop;
            writes += (r.message_type == WRITE) as usize;
            *count.lock().unwrap() = writes;
            if stops { vec![Action::Exit] } else { vec![] }
        });
        c.session().unwrap();
        let r = run(&mut Session::open(opened(&c, "8")).unwrap(), format!("put --yes {} 8:ONE", pc.display()));
        let mut s = Session::open(on_image(&path)).unwrap();
        run(&mut s, format!("get --yes 8:KEPT {}", out.display())).unwrap();
        assert!(std::fs::read(&out).unwrap() == bytes(12 * 254, 1), "{stop}");
        run(&mut s, format!("get --yes 8:ONE {}", out.display())).unwrap();
        let one = std::fs::read(&out).unwrap();
        if r.is_ok() {
            assert!(one == new);
            requests = *seen.lock().unwrap();
            break;
        }
        assert!(one == bytes(12 * 254, 2) || one == new, "{stop}");
    }
    // Data, then the map, the directory and the map.
    assert!(requests > 4, "{requests}");

    let path = file("cbm-stops-bad.d64", &std::fs::read(&old).unwrap());
    let d = Cbm { cylinders: 35, formats_tracks: true, bad_write: (0..21).map(|s| (16, s)).collect(), ..drive(&path) };
    let (c, sim) = start(vec![d], TRACKS_FIT, |_| vec![]);
    c.session().unwrap();
    let e = run(&mut Session::open(opened(&c, "8")).unwrap(), format!("put --yes {} 8:ONE", pc.display())).unwrap_err();
    assert!(e.starts_with("8: track 16: sector ") && e.contains(" write failed after "), "{e}");
    assert!(sim.drive(0, |d| d.writes.iter().all(|w| w.0 != 18)), "no map and no directory");
}

/// The disk is swapped while `put` writes. Nothing is written to the new disk after the track
/// that was being written, and `put` fails.
#[test]
fn a_put_stops_when_the_disk_is_swapped() {
    // The drive, whether the ROM has its own code for it and reports a change, and whether the
    // drive records one.
    let drives = [
        (cbm::D1541, cbm::D64, "d64", true, true),
        (cbm::D1541, cbm::D64, "d64", false, true),
        (cbm::D1571, cbm::D71, "d71", true, true),
        (cbm::D1571, cbm::D71, "d71", false, true),
        (cbm::D1581, cbm::D81, "d81", false, true),
        (cbm::D2031, cbm::D64, "d64", false, true),
        (cbm::D2040, cbm::D67, "d67", false, false),
        (cbm::D4040, cbm::D64, "d64", false, false),
        (cbm::D8050, cbm::D80, "d80", false, true),
        (cbm::D8250, cbm::D82, "d82", false, true),
        (cbm::SD2IEC, cbm::D64, "d64", false, false),
    ];
    thread::scope(|scope| {
        for first in 0..4 {
            scope.spawn(move || (first..drives.len()).step_by(4).for_each(|n| put_and_swap(n, drives[n])));
        }
    });
}

/// Two empty disks have the same directory, and their names are in the map's sector. The second
/// gets sectors of the file and not its entry.
#[test]
fn a_put_stops_when_an_empty_disk_is_swapped() {
    let on_image = |path: &PathBuf| Arc::new(Disk::new(Box::new(FileBackend::open(path).unwrap())));
    let pc = file("cbm-swap-empty.prg", &bytes(3 * 254, 77));
    let made = |name: &'static str| {
        let path = file(&format!("cbm-swap-empty-{name}.d64"), &vec![0; D64]);
        assert!(format(&on_image(&path), Some(&path), Options { id: Some("AA"), ..named(name) }, false, true).unwrap());
        path
    };
    for after in 1..3 {
        let (old, new) = (made("FIRST"), made("SECOND"));
        let empty = std::fs::read(&new).unwrap();
        let swap = Some(cbm::Swap { after, reads: false, disk: open(&new), recorded: false });
        let (disk, sim) = one_with(&old, 65024, |d| (d.model, d.swap) = (cbm::SD2IEC, swap));
        let r = Session::open(disk).unwrap().run(&Line::try_parse_from(["put", pc.to_str().unwrap(), "8:NEW"]).unwrap().command);
        assert_eq!(r.unwrap_err(), "8: disk swapped mid-command", "{after}");
        assert_eq!(sim.drive(0, |d| d.writes.len()), 3, "{after}");
        assert!(std::fs::read(&new).unwrap()[HEADER..][..19 * 256] == empty[HEADER..][..19 * 256], "{after}");
    }
}

fn put_and_swap(at: usize, (kind, size, extension, own_code, recorded): (&'static str, u64, &str, bool, bool)) {
    let on_image = |path: &PathBuf| Arc::new(Disk::new(Box::new(FileBackend::open(path).unwrap())));
    let run = |s: &mut Session, line: String| s.run(&Line::try_parse_from(line.split(' ')).unwrap().command);
    let pc = file(&format!("cbm-swap-{at}-new.prg"), &bytes(45 * 254, 77));
    let made = |name: &'static str, id: &'static str, blocks: usize| {
        let path = file(&format!("cbm-swap-{at}-{name}-{id}.{extension}"), &vec![0; size as usize]);
        assert!(format(&on_image(&path), Some(&path), Options { id: Some(id), ..named(name) }, false, true).unwrap());
        for (name, blocks) in [("KEPT", blocks), (name, 3)] {
            let pc = file(&format!("cbm-swap-{at}-kept.prg"), &bytes(blocks * 254, blocks as u32));
            run(&mut Session::open(on_image(&path)).unwrap(), format!("put {} 8:{name}", pc.display())).unwrap();
        }
        std::fs::read(&path).unwrap()
    };
    let first = made("FIRST", "AA", 12);
    let (mut total, mut total_reads) = (0, 0);
    // The last is a copy of the first disk.
    for (n, second) in [made("SECOND", "BB", 60), made("SECOND", "AA", 60), first.clone()].into_iter().enumerate() {
        let is_copy = n == 2;
        let while_writing = (0..100).filter(|a| a % 6 < 2 || *a > 40).map(|a| (false, a));
        // It's over a file, so that is read before the first WRITE.
        let while_reading = (0..100).map(|a| (true, a));
        for (reads, after) in while_reading.chain(while_writing) {
            // The first time nothing is swapped.
            if total > 0 && after > if reads { total_reads } else { total } {
                continue;
            }
            let what = format!("{kind} {own_code} {recorded}, disk {n} after {after} of {total}, {reads}");
            let old = file(&format!("cbm-swap-{at}-a.{extension}"), &first);
            let new = file(&format!("cbm-swap-{at}-b.{extension}"), &second);
            let dual = matches!(kind, cbm::D2040 | cbm::D4040 | cbm::D8050 | cbm::D8250);
            let start_with = |swap| {
                let d = Cbm {
                    model: kind,
                    formats_tracks: own_code,
                    cylinders: if own_code { 35 } else { 0 },
                    reports_changes: own_code,
                    swap,
                    second: dual.then(|| Box::new(Cbm { model: kind, number: 1, ..Cbm::default() })),
                    ..drive(&old)
                };
                // The simulator ends with the session. macOS has room for 511.
                let (c, sim) = start(vec![d], 65024, |r| if r.message_type == BYE { vec![Action::Exit] } else { vec![] });
                c.session().unwrap();
                (c, sim)
            };
            let name = if dual { "8:0" } else { "8" };
            let put = format!("put --yes {} {name}:{}", pc.display(), if reads { "KEPT" } else { "NEW" });
            if total == 0 {
                let (c, sim) = start_with(None);
                let mut s = Session::open(opened(&c, name)).unwrap();
                run(&mut s, format!("put {} {name}:NEW", pc.display())).unwrap();
                total = sim.drive(0, |d| d.writes.len());
                // Those of the file, and of the directory before it.
                total_reads = 12;
                assert!(total > 45, "{what}");
                c.bye(Reason::Finished, "");
                std::fs::write(&old, &first).unwrap();
            }
            let (c, sim) = start_with(Some(cbm::Swap { after, reads, disk: open(&new), recorded }));
            let Ok((opened, _)) = c.pair(name, name, None) else {
                assert!(reads && std::fs::read(&new).unwrap() == second, "{what}");
                c.bye(Reason::Finished, "");
                continue;
            };
            let mut s = Session::open_shell(disk(opened)).unwrap();
            s.start_at_first_volume();
            let r = run(&mut s, put);
            let writes = sim.drive(0, |d| d.writes.clone());
            let changed = std::fs::read(&new).unwrap().chunks(256).zip(second.chunks(256)).filter(|(a, b)| a != b).count();
            let late = &writes[after.min(writes.len())..];
            if reads {
                // The disk is the new one from the start, or `put` stops before it writes.
                c.bye(Reason::Finished, "");
                assert!(std::fs::read(&old).unwrap() == first, "{what}");
                if r.is_ok() {
                    let out = file(&format!("cbm-swap-{at}-out.prg"), b"");
                    let own = if is_copy { "FIRST" } else { "SECOND" };
                    for (name, data) in [("KEPT", bytes(45 * 254, 77)), (own, bytes(3 * 254, 3))] {
                        run(&mut Session::open(on_image(&new)).unwrap(), format!("get --yes 8:{name} {}", out.display())).expect(&what);
                        assert!(std::fs::read(&out).unwrap() == data, "{what}: {name}");
                    }
                    let data = std::fs::read(&new).unwrap();
                    run(&mut Session::open(on_image(&new)).unwrap(), "validate".into()).unwrap();
                    assert!(std::fs::read(&new).unwrap() == data, "{what}: the map");
                } else {
                    assert_eq!(changed, 0, "{what}: {r:?}");
                }
                continue;
            }
            if own_code && after == total {
                // The ROM's own code writes nothing after the change.
                r.expect(&what);
                assert_eq!(changed, 0, "{what}");
            } else if is_copy && after == 0 && r.is_ok() {
                // There's nothing that isn't on the copy yet, and it has the entire file.
                assert_eq!(writes.len(), total, "{what}");
            } else {
                assert_eq!(r.expect_err(&what), format!("{name}: disk swapped mid-command"), "{what}");
                assert!(!own_code || late.is_empty(), "{what}: {late:?}");
                // Only what was written shows that a copy is another disk. The sectors of the first
                // two tracks are free on it.
                let tracks: BTreeSet<_> = late.iter().map(|w| w.0).collect();
                assert!(tracks.len() <= if is_copy { 2 } else { 1 }, "{what}: {late:?}");
                assert!(changed <= late.len(), "{what}");
                // The shell goes on with the new disk.
                s.refresh().unwrap();
                assert_eq!(s.prompt(), if is_copy { "FIRST:> " } else { "SECOND:> " }, "{what}");
            }
            c.bye(Reason::Finished, "");
            let out = file(&format!("cbm-swap-{at}-out.prg"), b"");
            run(&mut Session::open(on_image(&old)).unwrap(), format!("get --yes 8:KEPT {}", out.display())).unwrap();
            assert!(std::fs::read(&out).unwrap() == bytes(12 * 254, 12), "{what}");
        }
    }
}

/// The same for the other commands that write files, at each sector that they write.
#[test]
fn every_command_stops_when_the_disk_is_swapped() {
    let on_image = |path: &PathBuf| Arc::new(Disk::new(Box::new(FileBackend::open(path).unwrap())));
    let run = |s: &mut Session, line: &str| s.run(&Line::try_parse_from(line.split(' ')).unwrap().command);
    let lines = ["rm --yes 8:KEPT", "mv 8:KEPT 8:OTHER", "cp 8:KEPT 8:COPY", "validate", "mkdir --blocks 120 8:SUB"];
    for (kind, size, extension, own_code) in
        [(cbm::D1541, cbm::D64, "d64", true), (cbm::D1581, cbm::D81, "d81", false), (cbm::D4040, cbm::D64, "d64", false)]
    {
        let made = |name: &'static str, blocks: usize| {
            let path = file(&format!("cbm-swap-all-{name}.{extension}"), &vec![0; size as usize]);
            assert!(format(&on_image(&path), Some(&path), Options { id: Some("AA"), ..named(name) }, false, true).unwrap());
            let kept = file("cbm-swap-all.prg", &bytes(blocks * 254, blocks as u32));
            run(&mut Session::open(on_image(&path)).unwrap(), &format!("put {} 8:KEPT", kept.display())).unwrap();
            let mut data = std::fs::read(&path).unwrap();
            // A block that is marked used and isn't, for validate to correct.
            let map = if size == cbm::D81 { 0x61900 + 0x10 } else { HEADER + 4 };
            data[map] -= 1;
            data[map + 1] &= 0xFE;
            data
        };
        let (first, second) = (made("FIRST", 12), made("SECOND", 60));
        for line in lines.iter().filter(|l| size == cbm::D81 || !l.starts_with("mkdir")) {
            let line = if kind == cbm::D4040 { line.replace("8:", "8:0:") } else { line.to_string() };
            for after in 0.. {
                let what = format!("{kind} {line} {after}");
                let old = file(&format!("cbm-swap-all-a.{extension}"), &first);
                let new = file(&format!("cbm-swap-all-b.{extension}"), &second);
                let d = Cbm {
                    model: kind,
                    formats_tracks: own_code,
                    cylinders: if own_code { 35 } else { 0 },
                    reports_changes: own_code,
                    swap: Some(cbm::Swap { after, reads: false, disk: open(&new), recorded: true }),
                    second: (kind == cbm::D4040).then(|| Box::new(Cbm { model: kind, number: 1, ..Cbm::default() })),
                    ..drive(&old)
                };
                let name = if d.second.is_some() { "8:0" } else { "8" };
                let (c, sim) = start(vec![d], 65024, |r| if r.message_type == BYE { vec![Action::Exit] } else { vec![] });
                c.session().unwrap();
                let r = run(&mut Session::open(opened(&c, name)).unwrap(), &line);
                c.bye(Reason::Finished, "");
                let writes = sim.drive(0, |d| d.writes.clone());
                let changed = std::fs::read(&new).unwrap().chunks(256).zip(second.chunks(256)).filter(|(a, b)| a != b).count();
                if after > writes.len() {
                    r.unwrap();
                    assert!(after > 1, "{what}");
                    break;
                }
                if own_code && r.is_ok() {
                    // The ROM's own code writes nothing after the change.
                    assert_eq!((after, changed), (writes.len(), 0), "{what}");
                    continue;
                }
                assert_eq!(r.expect_err(&what), format!("{name}: disk swapped mid-command"), "{what}");
                let late = &writes[after..];
                assert!(changed <= late.len() && late.iter().all(|w| w.0 == late[0].0), "{what}: {late:?}");
            }
        }
    }
}

/// A drive that is switched off ends the job too. It has no second line.
#[test]
fn a_job_ends_when_its_drive_is_switched_off() {
    let a = file("cbm-off.d64", &d64(37, "A", b"AA"));
    for write in [false, true] {
        let mut sent = 0;
        let (c, sim) = start(vec![drive(&a)], 256, move |r| {
            sent += matches!(r.message_type, READ | WRITE) as usize;
            if sent > 30 && matches!(r.message_type, READ | WRITE | crate::codes::DRIVE_COMMAND) {
                return vec![Action::Status(crate::codes::DRIVE_ABSENT)];
            }
            vec![]
        });
        c.session().unwrap();
        let d = opened(&c, "8");
        let r = if write { write_disk(&d, &a, true, false) } else { read_disk(&d, &out_of("cbm-off-out"), true) };
        let state = if write { "\nDrive 8 partially written." } else { "" };
        assert_eq!(r.unwrap_err(), format!("8: drive not responding{state}"));
        assert_eq!(sim.count(READ) + sim.count(WRITE), 31, "nothing is sent after it");
        assert!(!out_of("cbm-off-out").exists());
    }
}

fn out_of(name: &str) -> PathBuf {
    file(name, &[]).with_extension("d64")
}

fn copied(c: &Connection, from: &str, to: &str) -> Result<bool, String> {
    let (a, b) = c.pair(from, to, None).unwrap();
    copy(&disk(a), Some(&disk(b.unwrap())), true, no_swap)
}

/// When the drive copied from fails a COPY_TRACK, that track's data cross USB.
#[test]
fn a_failed_copy_track_is_copied_by_sector() {
    let src = d64(30, "SOURCE", b"SC");
    let a = file("cbm-copyfail-a.d64", &src);
    let b = file("cbm-copyfail-b.d64", &d64(31, "DEST", b"DS"));
    let mut copies = 0;
    let (c, sim) = start(vec![drive(&a), drive(&b)], 256, move |r| {
        copies += (r.message_type == COPY_TRACK) as u32;
        let fail = r.message_type == COPY_TRACK && copies == 3;
        if fail { vec![Action::Status(crate::codes::DRIVE_ERROR)] } else { vec![] }
    });
    let from = disk(c.drive("8").unwrap());
    let to = disk(c.drive("9").unwrap());
    assert!(copy(&from, Some(&to), true, no_swap).unwrap());
    assert_eq!(std::fs::read(&b).unwrap(), src);
    assert_eq!((sim.count(COPY_TRACK), sim.count(READ), sim.count(WRITE)), (35, 21, 21));
}

#[test]
fn copies_in_one_drive() {
    let src = d64(32, "SOURCE", b"SC");
    let a = file("cbm-swap-a.d64", &src);
    let b = file("cbm-swap-b.d64", &d64(33, "DEST", b"DS"));
    let (disk, sim) = one(&a, |_| {});
    // The disk read is still in the drive after the first wait.
    let mut calls = 0;
    let done = copy(&disk, None, true, || {
        calls += 1;
        if calls == 2 {
            sim.drive(0, |d| d.insert(Some(open(&b))));
        }
        Ok(())
    });
    assert!(done.unwrap());
    assert_eq!(calls, 2);
    assert_eq!(std::fs::read(&b).unwrap(), src);
    assert_eq!(std::fs::read(&a).unwrap(), src);
}

#[derive(Parser)]
#[command(no_binary_name = true)]
struct Line {
    #[command(subcommand)]
    command: FileCommand,
}

#[test]
fn file_commands_on_an_unformatted_disk() {
    let src = d64(34, "FILES", b"FI");
    let path = file("cbm-files.d64", &src);
    let (disk, _) = one(&path, |d| d.unformatted = true);
    let e = Session::open(disk).err().unwrap();
    assert_eq!(e, "8: disk missing or unreadable: 21,READ ERROR,18,00");
}

#[test]
fn drives_are_listed_one_response_at_a_time() {
    let path = file("cbm-list.d64", &d64(36, "X", b"XX"));
    let (c, sim) = start((0..4).map(|_| drive(&path)).collect(), 256, |_| vec![]);
    assert_eq!(c.drive("11").unwrap().name(), "11");
    assert_eq!(sim.count(crate::codes::LIST_DRIVES), 5);
    assert_eq!(c.machine().to_string(), "C64");
    for n in 0..3 {
        assert!(sim.drive(n, |d| d.commands.is_empty()), "nothing sent to a drive that wasn't selected");
    }
}

/// An image of `size` bytes of pseudo-random data with a drive's own header.
fn image_of(size: u64, seed: u32, name: &str, id: &[u8; 2]) -> Vec<u8> {
    let mut d = bytes(size as usize, seed);
    let (at, start, name_at, id_at) = match size {
        cbm::D81 => (0x61800, [40, 3, b'D', 0], 0x04, 0x16),
        cbm::D71 => (HEADER, [18, 1, b'A', 0x80], 0x90, 0xA2),
        _ => (HEADER, [18, 1, b'A', 0], 0x90, 0xA2),
    };
    let h = &mut d[at..at + 256];
    h[..4].copy_from_slice(&start);
    h[name_at..id_at + 7].fill(0xA0);
    h[name_at..name_at + name.len()].copy_from_slice(name.as_bytes());
    h[id_at..id_at + 2].copy_from_slice(id);
    d
}

/// Drive 8 of `model` with `path` in it, on a machine with room for entire
/// tracks.
fn model(path: &PathBuf, model: &'static str) -> (Arc<Disk>, Sim) {
    one_with(path, TRACKS_FIT, |d| d.model = model)
}

const MODELS: [(&str, u64, &str); 3] = [
    (cbm::D1541, cbm::D64, "d64"),
    (cbm::D1571, cbm::D71, "d71"),
    (cbm::D1581, cbm::D81, "d81"),
];

#[test]
fn every_drive_reads_writes_and_copies_its_disks() {
    for (n, (drive_model, size, extension)) in (0..).zip(MODELS) {
        let (src, new) = (image_of(size, 50 + n, "OLD", b"OL"), image_of(size, 60 + n, "NEW", b"NW"));
        let path = file(&format!("cbm-every.{extension}"), &src);
        let other = file(&format!("cbm-every-new.{extension}"), &new);
        let out = file(&format!("cbm-every-out.{extension}"), b"");
        let (a, _) = model(&path, drive_model);
        assert!(read_disk(&a, &out, true).unwrap(), "{extension}");
        assert_eq!(std::fs::read(&out).unwrap(), src, "{extension}");
        assert!(write_disk(&a, &other, true, false).unwrap(), "{extension}");
        assert_eq!(std::fs::read(&path).unwrap(), new, "{extension}");
        std::fs::write(&other, &src).unwrap();
        let with = |p| Cbm {
            model: drive_model,
            ..drive(p)
        };
        let (from, to, sim) = two(with(&path), with(&other));
        assert!(copy(&from, Some(&to), true, no_swap).unwrap(), "{extension}");
        assert_eq!(std::fs::read(&other).unwrap(), new, "{extension}");
        let formatted = sim.drive(1, |d| d.commands.iter().any(|c| c.starts_with('N')));
        assert!(!formatted, "{extension}");
    }
}

#[test]
fn every_drive_formats_and_tests_its_disks() {
    for (drive_model, size, extension) in MODELS {
        let path = file(&format!("cbm-format-every.{extension}"), &vec![0; size as usize]);
        let (disk, sim) = one_with(&path, TRACKS_FIT, |d| {
            d.model = drive_model;
            d.unformatted = true;
        });
        let options = Options {
            name: Some("One"),
            id: Some("a7"),
            ..Options::default()
        };
        assert!(format(&disk, None, options, false, true).unwrap(), "{extension}");
        assert!(sim.commands().contains(&"N0:ONE,A7".to_string()), "{:?}", sim.commands());
        assert_eq!(volume::name(&disk).as_deref(), Some("ONE"), "{extension}");
        assert_eq!(std::fs::metadata(&path).unwrap().len(), size, "{extension}");
        assert!(format(&disk, None, named("Two"), true, true).unwrap(), "{extension}");
        assert_eq!(volume::name(&disk).as_deref(), Some("TWO"), "{extension}");
        assert!(test_floppy(&disk, 1, options, true).unwrap(), "{extension}");
        assert!(sim.commands().contains(&"N0:TEST,A7".to_string()), "{:?}", sim.commands());
        let l = layout_of(&disk).unwrap();
        assert_eq!(l.bytes(), size, "{extension}");
        // The test's last pattern is on the last track.
        let last = l.tracks().last().unwrap();
        let p = pattern(l.tracks().len() - 1, l.tracks().len(), 0);
        let got = std::fs::read(&path).unwrap();
        assert_eq!(got[last.offset as usize..][..256], sim::random_pattern(p.seed, p.mask, 256), "{extension}");
        assert_eq!(volume::name(&disk).as_deref(), Some("ONE"), "{extension}");
    }
}

/// Every drive writes to a disk of another DOS version, and quick formats it.
#[test]
fn every_drive_accepts_another_dos_version() {
    for (drive_model, size, extension) in MODELS {
        let mut old = image_of(size, 70, "OLD", b"OL");
        let header = if size == cbm::D81 { 0x61800 } else { HEADER };
        old[header + 2] = 0x55;
        let path = file(&format!("cbm-version-every.{extension}"), &old);
        let image = file(&format!("cbm-version-every-new.{extension}"), &old);
        let (disk, _) = model(&path, drive_model);
        assert!(write_disk(&disk, &image, true, false).unwrap(), "{extension}");
        assert_eq!(std::fs::read(&path).unwrap(), old, "{extension}");
        assert_eq!(volume::name(&disk), None, "{extension}");
        assert!(format(&disk, None, named("ok"), true, true).unwrap(), "{extension}");
        assert_eq!(volume::name(&disk).as_deref(), Some("OK"), "{extension}");
    }
}

/// A quick format of a disk with another DOS version stops when the drive fails the
/// command that makes it accept the version.
#[test]
fn a_quick_format_stops_when_the_version_is_not_accepted() {
    let mut old = d64(73, "OLD", b"OL");
    old[HEADER + 2] = 0x55;
    let path = file("cbm-version-fails.d64", &old);
    let (c, sim) = start(vec![drive(&path)], 256, |r| {
        let accepts = r.message_type == crate::codes::DRIVE_COMMAND && r.payload[8..].starts_with(b"M-W");
        if accepts { vec![Action::Status(crate::codes::DRIVE_TIMEOUT)] } else { vec![] }
    });
    let disk = disk(c.drive("8").unwrap());
    let e = format(&disk, None, named("New"), true, true).unwrap_err();
    assert!(e.starts_with("8: drive timeout after "), "{e}");
    assert_eq!(sim.count(WRITE), 0);
    let commands = sim.commands();
    assert_eq!(commands.iter().filter(|c| c.starts_with('N')).count(), 1, "{commands:?}");
    assert!(std::fs::read(&path).unwrap() == old);
}

#[test]
fn every_drive_detects_write_protection() {
    for (drive_model, size, extension) in MODELS {
        let path = file(&format!("cbm-protect-every.{extension}"), &image_of(size, 71, "X", b"XX"));
        let (disk, _) = one_with(&path, TRACKS_FIT, |d| {
            d.model = drive_model;
            d.write_protected = true;
        });
        let e = write_disk(&disk, &path, true, false).unwrap_err();
        assert_eq!(e, "8: write-protected", "{extension}");
    }
}

#[test]
fn a_1581_detects_that_it_has_no_disk() {
    let path = file("cbm-none.d81", &image_of(cbm::D81, 72, "X", b"XX"));
    let (disk, _) = one_with(&path, TRACKS_FIT, |d| {
        d.model = cbm::D1581;
        d.disk = None;
    });
    assert_eq!(read_disk(&disk, &path, true).unwrap_err(), "8: no disk");
    assert_eq!(format(&disk, None, Options::default(), false, true).unwrap_err(), "8: no disk");
    assert_eq!(Session::open(disk).err().as_deref(), Some("8: no disk"));
}

/// A 1571 has one-sided and two-sided disks. The number of sides is in the
/// disk's header.
#[test]
fn a_1571_reads_a_one_sided_disk() {
    let src = image_of(cbm::D64, 73, "ONE", b"ON");
    let path = file("cbm-1571-one.d64", &src);
    let (disk, sim) = model(&path, cbm::D1571);
    assert_eq!(layout_of(&disk).unwrap().kind, commodore::D1541);
    let out = file("cbm-1571-one-out.d64", b"");
    assert!(read_disk(&disk, &out, true).unwrap());
    assert_eq!(std::fs::read(&out).unwrap(), src);
    let e = read_disk(&disk, Path::new("x.d71"), true).unwrap_err();
    assert_eq!(e, "x.d71: .d64 file required for drive 8");
    let e = write_disk(&disk, Path::new("x.d81"), true, false).unwrap_err();
    assert_eq!(e, "x.d81: .d71 or .d64 file required for drive 8");
    assert!(!sim.commands().iter().any(|c| c.starts_with('N')));
}

#[test]
fn a_two_sided_image_on_a_one_sided_disk_formats_it() {
    let new = image_of(cbm::D71, 74, "TWO", b"TW");
    let path = file("cbm-1571-grow.d64", &image_of(cbm::D64, 75, "ONE", b"ON"));
    let image = file("cbm-1571-grow-new.d71", &new);
    let (disk, sim) = model(&path, cbm::D1571);
    assert!(write_disk(&disk, &image, true, false).unwrap());
    assert_eq!(std::fs::read(&path).unwrap(), new);
    assert!(sim.commands().contains(&"N0:COPY,TW".to_string()), "{:?}", sim.commands());
}

/// The second side stays as it was. The header is then a one-sided disk's.
#[test]
fn a_one_sided_image_on_a_two_sided_disk() {
    let new = image_of(cbm::D64, 76, "ONE", b"ON");
    let path = file("cbm-1571-shrink.d71", &image_of(cbm::D71, 77, "TWO", b"TW"));
    let image = file("cbm-1571-shrink-new.d64", &new);
    let (disk, sim) = model(&path, cbm::D1571);
    assert!(write_disk(&disk, &image, true, false).unwrap());
    assert_eq!(std::fs::read(&path).unwrap()[..D64], new);
    assert!(!sim.commands().iter().any(|c| c.starts_with('N')));
    disk.media().unwrap();
    assert_eq!(layout_of(&disk).unwrap().kind, commodore::D1541);
}

/// A disk is formatted with the sides of the image that is written to it.
#[test]
fn an_unformatted_disk_in_a_1571_gets_the_sides_of_the_image() {
    for (size, extension, modes) in [(cbm::D64, "d64", 1), (cbm::D71, "d71", 0)] {
        let new = image_of(size, 78, "NEW", b"NW");
        let path = file(&format!("cbm-1571-blank-{extension}.img"), &[0; 256]);
        let image = file(&format!("cbm-1571-blank-new.{extension}"), &new);
        let (disk, sim) = one_with(&path, TRACKS_FIT, |d| {
            d.model = cbm::D1571;
            d.unformatted = true;
        });
        assert!(write_disk(&disk, &image, true, false).unwrap(), "{extension}");
        assert_eq!(std::fs::read(&path).unwrap(), new, "{extension}");
        let one_sided = sim.commands().iter().filter(|c| c.as_str() == "U0>M0").count();
        assert_eq!(one_sided, modes, "{extension}");
    }
}

#[test]
fn copies_between_a_1541_and_a_1571() {
    let src = image_of(cbm::D64, 79, "ONE", b"ON");
    let a = file("cbm-mixed-a.d64", &src);
    let b = file("cbm-mixed-b.d71", &image_of(cbm::D71, 80, "TWO", b"TW"));
    let with_1571 = || Cbm {
        model: cbm::D1571,
        ..drive(&b)
    };
    let (from, to, _) = two(drive(&a), with_1571());
    assert!(copy(&from, Some(&to), true, no_swap).unwrap());
    assert_eq!(std::fs::read(&b).unwrap()[..D64], src);

    std::fs::write(&b, image_of(cbm::D71, 81, "TWO", b"TW")).unwrap();
    let (from, to, _) = two(with_1571(), drive(&a));
    assert_eq!(copy(&from, Some(&to), true, no_swap).unwrap_err(), "9: 1571 drive required. The disk in drive 8 is double-sided");
    assert_eq!(std::fs::read(&a).unwrap(), src);
}

#[test]
fn a_disk_copied_to_another_size_of_drive() {
    let small = file("cbm-sizes-a.d64", &d64(82, "SMALL", b"SM"));
    let large = file("cbm-sizes-b.d81", &image_of(cbm::D81, 83, "LARGE", b"LG"));
    let with_1581 = || Cbm { model: cbm::D1581, ..drive(&large) };
    let (from, to, _) = two(drive(&small), with_1581());
    assert_eq!(copy(&from, Some(&to), true, no_swap).unwrap_err(), "9: 1541-compatible drive required");
    let (from, to, _) = two(with_1581(), drive(&small));
    assert_eq!(copy(&from, Some(&to), true, no_swap).unwrap_err(), "9: 1581 drive required");
    // An SD2IEC has images of every size.
    let double = file("cbm-sizes-c.d71", &image_of(cbm::D71, 84, "DOUBLE", b"DB"));
    let (from, to, _) = two(Cbm { model: cbm::D1571, ..drive(&double) }, Cbm { model: cbm::SD2IEC, ..drive(&small) });
    assert_eq!(copy(&from, Some(&to), true, no_swap).unwrap_err(), "9: 1571 drive or .d71 image required");
}

/// A drive that isn't one of the client's models works when its disk is one the
/// client recognises.
#[test]
fn an_unknown_drive_uses_the_disks_header() {
    for (n, (_, size, extension)) in (0..).zip(MODELS) {
        let (src, new) = (image_of(size, 90 + n, "OLD", b"OL"), image_of(size, 95 + n, "NEW", b"NW"));
        let path = file(&format!("cbm-sd2iec.{extension}"), &src);
        let image = file(&format!("cbm-sd2iec-new.{extension}"), &new);
        let out = file(&format!("cbm-sd2iec-out.{extension}"), b"");
        let (disk, _) = model(&path, cbm::SD2IEC);
        assert_eq!(volume::name(&disk).as_deref(), Some("OLD"), "{extension}");
        assert!(read_disk(&disk, &out, true).unwrap(), "{extension}");
        assert_eq!(std::fs::read(&out).unwrap(), src, "{extension}");
        assert!(write_disk(&disk, &image, true, false).unwrap(), "{extension}");
        assert_eq!(std::fs::read(&path).unwrap(), new, "{extension}");
        assert!(format(&disk, None, named("Mine"), false, true).unwrap(), "{extension}");
        assert_eq!(volume::name(&disk).as_deref(), Some("MINE"), "{extension}");
        assert!(test_floppy(&disk, 1, named("Tested"), true).unwrap(), "{extension}");
        assert_eq!(volume::name(&disk).as_deref(), Some("TESTED"), "{extension}");
    }
}

#[test]
fn an_unknown_drive_with_an_unknown_disk() {
    let mut other = image_of(cbm::D64, 100, "X", b"XX");
    other[HEADER + 2] = 0x55;
    let path = file("cbm-unknown.d64", &other);
    let open = |setup: &dyn Fn(&mut Cbm)| {
        let mut d = Cbm {
            model: cbm::SD2IEC,
            ..drive(&path)
        };
        setup(&mut d);
        let (c, _) = start(vec![d], 256, |_| vec![]);
        c.drive("8").err().map(|e| e.to_string())
    };
    assert_eq!(open(&|_| {}).as_deref(), Some("8: unknown disk"));
    assert_eq!(open(&|d| d.unformatted = true).as_deref(), Some("8: disk missing or unreadable: 21,READ ERROR,18,00"));
}

#[test]
fn creates_image_files() {
    for (_, size, extension) in MODELS {
        let path = file(&format!("cbm-create.{extension}"), b"");
        std::fs::remove_file(&path).unwrap();
        let l = image::for_file(&path).unwrap().only_layout().unwrap();
        let options = Options {
            name: Some("Fresh"),
            id: Some("f1"),
            ..Options::default()
        };
        assert!(create_image(&path, &l, options, true).unwrap(), "{extension}");
        let got = std::fs::read(&path).unwrap();
        let f = crate::fs::cbm::for_layout(&l).unwrap();
        let mut want = vec![0; size as usize];
        for (n, data) in f.empty(&l, b"FRESH", *b"F1") {
            want[n as usize * 256..][..256].copy_from_slice(&data);
        }
        assert_eq!(got, want, "{extension}");
        // It isn't replaced by creating it again.
        assert!(create_image(&path, &l, options, true).is_err());

        // A quick format of an image keeps its ID and its other sectors.
        let mut used = got.clone();
        used[..256].fill(0xEE);
        std::fs::write(&path, &used).unwrap();
        let disk = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
        assert!(format(&disk, Some(&path), named("Quick"), true, true).unwrap(), "{extension}");
        let h = crate::fs::cbm::volume::header(&disk, &l, f).unwrap();
        assert_eq!((f.name(&h).as_deref(), f.id(&h)), (Some("QUICK"), Some(*b"F1")), "{extension}");
        assert_eq!(std::fs::read(&path).unwrap()[..256], [0xEE; 256]);
        assert!(format(&disk, Some(&path), named("Full"), false, true).unwrap(), "{extension}");
        assert_eq!(std::fs::read(&path).unwrap()[..256], [0; 256]);
    }
}

#[test]
fn options_for_another_disk() {
    let id = Options {
        id: Some("a1"),
        ..Options::default()
    };
    let e = Volume::new(&crate::layout::amiga::dd(), id).unwrap_err();
    assert_eq!(e, "--id requires a CBM DOS disk");
    let v = Volume::new(&commodore::d1541(), Options::default()).unwrap();
    assert!(v.id().unwrap().iter().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit()));
}

/// A two-sided drive formats one side with `--single-sided`, as a 1541 does.
#[test]
fn one_side_of_a_disk_in_a_1571() {
    let options = Options { single_sided: true, ..named("One") };
    let path = file("cbm-one-side.d71", &image_of(cbm::D71, 80, "OLD", b"OL"));
    let (disk, sim) = model(&path, cbm::D1571);
    assert!(format(&disk, None, options, false, true).unwrap());
    assert!(sim.commands().contains(&"U0>M0".to_string()));
    assert_eq!(std::fs::metadata(&path).unwrap().len(), cbm::D64);
    assert_eq!(layout_of(&disk).unwrap().kind, commodore::D1541);
    assert!(test_floppy(&disk, 1, options, true).unwrap());
    assert_eq!(std::fs::metadata(&path).unwrap().len(), cbm::D64);
    assert_eq!(volume::name(&disk).as_deref(), Some("ONE"));
    // Without the option it has two again.
    assert!(format(&disk, None, named("Two"), false, true).unwrap());
    assert_eq!(std::fs::metadata(&path).unwrap().len(), cbm::D71);

    let path = file("cbm-one-side.d64", &d64(81, "OLD", b"OL"));
    let (disk, _) = one(&path, |_| {});
    let want = "--single-sided requires a 1571 drive";
    assert_eq!(format(&disk, None, single_sided(), false, true).unwrap_err(), want);
    assert_eq!(test_floppy(&disk, 1, single_sided(), true).unwrap_err(), want);
    let image = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
    assert_eq!(format(&image, Some(&path), single_sided(), false, true).unwrap_err(), want);
}

fn single_sided() -> Options<'static> {
    Options { single_sided: true, ..Options::default() }
}

/// The shell finds a new disk before its next command, in every kind of drive.
#[test]
fn a_disk_changed_during_a_session() {
    let models = MODELS.iter().map(|&(m, size, e)| (m, size, e)).chain([(cbm::SD2IEC, cbm::D64, "sd.d64")]);
    for (drive_model, size, extension) in models {
        let formatted = |name: &'static str| {
            let path = file(&format!("cbm-change-{name}.{extension}"), &vec![0; size as usize]);
            let image: Arc<Disk> = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
            assert!(format(&image, Some(&path), named(name), false, true).unwrap());
            path
        };
        let (first, second) = (formatted("FIRST"), formatted("SECOND"));
        let (disk, sim) = model(&first, drive_model);
        let mut s = Session::open_shell(disk).unwrap();
        s.start_at_first_volume();
        let run = |s: &mut Session, line: &str| s.run(&Line::try_parse_from(line.split(' ')).unwrap().command);
        let notes = file("cbm-change.txt", b"notes");
        run(&mut s, &format!("put {} A", notes.display())).unwrap();
        assert_eq!(s.prompt(), "FIRST:> ");
        let sent = sim.commands().len();
        s.refresh().unwrap();
        assert_eq!(s.prompt(), "FIRST:> ");
        // One short command, for a drive whose memory addresses the client has.
        if drive_model != cbm::SD2IEC {
            assert_eq!(sim.commands().len(), sent + 1, "{extension}");
        }

        sim.drive(0, |d| d.insert(Some(open(&second))));
        s.refresh().unwrap();
        assert_eq!(s.prompt(), "SECOND:> ", "{extension}");
        assert_eq!(run(&mut s, "type A").unwrap_err(), "SECOND:A: not found");
        run(&mut s, &format!("put {} B", notes.display())).unwrap();

        if drive_model == cbm::SD2IEC {
            continue;
        }
        sim.drive(0, |d| d.insert(None));
        s.refresh().unwrap();
        let none = if drive_model == cbm::D1581 { "8: no disk" } else { "8: disk missing or unreadable: 21,READ ERROR,18,00" };
        assert_eq!(run(&mut s, "ls").unwrap_err(), none);
        s.refresh().unwrap();
        assert_eq!(run(&mut s, "ls").unwrap_err(), none);
        sim.drive(0, |d| d.insert(Some(open(&first))));
        s.refresh().unwrap();
        assert_eq!(s.prompt(), "FIRST:> ");
        run(&mut s, "type A").unwrap();
        run(&mut s, "rm A").unwrap();
    }
}

/// File commands on two simulated drives.
#[test]
fn copies_files_between_drives() {
    let (a, b) = (file("cbm-cp-a.d64", &vec![0; D64]), file("cbm-cp-b.d81", &vec![0; cbm::D81 as usize]));
    for path in [&a, &b] {
        let image: Arc<Disk> = Arc::new(Disk::new(Box::new(FileBackend::open(path).unwrap())));
        assert!(format(&image, Some(path), named("Files"), false, true).unwrap());
    }
    let (from, to, _sim) = two(drive(&a), Cbm { model: cbm::D1581, ..drive(&b) });
    let (mut from, mut to) = (Session::open(from).unwrap(), Session::open(to).unwrap());
    let run = |s: &mut Session, line: String| s.run(&Line::try_parse_from(line.split(' ')).unwrap().command);
    let data = bytes(3000, 5);
    let pc = file("cbm-cp.seq", &data);
    run(&mut from, format!("put {} 8:one", pc.display())).unwrap();
    let FileCommand::Cp(args) = Line::try_parse_from(["cp", "-r", "8:", "9:"]).unwrap().command else { unreachable!() };
    to.copy_from(&mut from, &args).unwrap();
    let out = file("cbm-cp-out.seq", b"");
    run(&mut to, format!("get --yes 9:one {}", out.display())).unwrap();
    assert_eq!(std::fs::read(&out).unwrap(), data);
}

/// A 1571 answers the commands that select its sides with a read error when the
/// disk is unformatted, but selects them.
#[test]
fn an_unformatted_disk_in_a_1571() {
    for (single_sided, size, kind) in [(false, cbm::D71, commodore::D1571), (true, cbm::D64, commodore::D1541)] {
        for test in [false, true] {
            let path = file("cbm-unformatted.d71", &vec![0; cbm::D71 as usize]);
            let (disk, _) = one_with(&path, TRACKS_FIT, |d| {
                d.model = cbm::D1571;
                d.unformatted = true;
            });
            let options = Options { single_sided, ..named("New") };
            let done = if test { test_floppy(&disk, 1, options, true) } else { format(&disk, None, options, false, true) };
            assert!(done.unwrap(), "{kind}");
            assert_eq!(std::fs::metadata(&path).unwrap().len(), size, "{kind}");
            assert_eq!(layout_of(&disk).unwrap().kind, kind);
            assert_eq!(volume::name(&disk).as_deref(), Some("NEW"));
        }
    }
}

/// The drive's own error is displayed when it can't format a disk.
#[test]
fn a_1571_without_a_disk() {
    let path = file("cbm-none.d71", &vec![0; cbm::D71 as usize]);
    let (disk, _) = one_with(&path, TRACKS_FIT, |d| {
        d.model = cbm::D1571;
        d.disk = None;
    });
    let e = Session::open(disk.clone()).err().unwrap();
    assert_eq!(e, "8: disk missing or unreadable: 21,READ ERROR,18,00");
    for single_sided in [false, true] {
        let options = Options { single_sided, ..named("New") };
        let e = format(&disk, None, options, false, true).unwrap_err();
        assert_eq!(e, "8: 21,READ ERROR,00,00\nFormat failed. Drive 8 may be partially erased.");
    }
}

/// A disk in each drive written with `--verify`, with an error for each sector in
/// the image file. `script` returns the faults for the disk at its path.
fn write_verified<S>(test: &str, setup: impl Fn(&mut Cbm), script: impl Fn(PathBuf) -> S, check: impl Fn(&str, &Disk, &[u8], Result<bool, String>))
where
    S: FnMut(&sim::Request) -> Vec<Action> + Send + 'static,
{
    for (n, (drive_model, size, extension)) in (0..).zip(MODELS) {
        let new = image_of(size, 120 + n, "NEW", b"NW");
        let path = file(&format!("cbm-{test}.{extension}"), &image_of(size, 110 + n, "OLD", b"OL"));
        let with_errors = [&new[..], &vec![5; size as usize / 256]].concat();
        let image = file(&format!("cbm-{test}-new.{extension}"), &with_errors);
        let mut d = Cbm {
            model: drive_model,
            ..drive(&path)
        };
        setup(&mut d);
        let (c, _) = start(vec![d], TRACKS_FIT, script(path.clone()));
        let disk = disk(c.drive("8").unwrap());
        let r = write_disk(&disk, &image, true, true);
        check(extension, &disk, &with_errors, r);
    }
}

#[test]
fn verifies_a_disk_that_matches() {
    write_verified("verify", |_| {}, |_| |_: &sim::Request| vec![], |extension, _, _, r| assert_eq!(r, Ok(true), "{extension}"));
}

#[test]
fn verify_finds_one_changed_byte() {
    let script = |path: PathBuf| at_read_back(1, move || change_last_byte(&path));
    write_verified("verify-changed", |_| {}, script, |extension, disk, data, r| {
        assert_eq!(r, Ok(false), "{extension}");
        let want = match extension {
            "d64" => "Track 35: sector 16 mismatch",
            "d71" => "Track 70: sector 16 mismatch",
            _ => "Track 80: sector 39 mismatch",
        };
        assert_eq!(verified(disk, data), [want], "{extension}");
    });
}

#[test]
fn verify_reports_sectors_it_cannot_read() {
    let setup = |d: &mut Cbm| d.bad_read = [(2, 5), (2, 7)].into();
    write_verified("verify-bad", setup, |_| |_: &sim::Request| vec![], |extension, disk, data, r| {
        assert_eq!(r, Ok(false), "{extension}");
        assert_eq!(verified(disk, data), ["Track 2: sectors 5, 7 unreadable"], "{extension}");
    });
}

#[test]
fn a_stopped_verify_says_so() {
    if !alone("floppy::cbm_tests::a_stopped_verify_says_so") {
        return;
    }
    write_verified("verify-stopped", |_| {}, |_| at_read_back(5, stop::request), |extension, _, _, r| {
        assert_eq!(r, Err("Verify aborted.".into()), "{extension}");
        stop::clear();
    });
}

/// `read-disk` adds an error for each sector when there is one, in the file's
/// order. `write-disk` doesn't use them.
#[test]
fn an_image_of_a_disk_with_bad_sectors_has_errors() {
    for (n, (drive_model, size, extension)) in (0..).zip(MODELS) {
        let src = image_of(size, 130 + n, "BAD", b"BD");
        let path = file(&format!("cbm-errors.{extension}"), &src);
        let out = file(&format!("cbm-errors-out.{extension}"), b"");
        let l = image::for_file(&path).unwrap().only_layout().unwrap();
        let sectors = l.sectors() as usize;
        let last = l.tracks().last().unwrap();
        let setup = |d: &mut Cbm| {
            d.model = drive_model;
            d.bad_read = [(2, 3), (last.number as u8, last.sectors as u8 - 1)].into();
            d.blank_tracks = [5].into();
        };
        for max_data in [256, TRACKS_FIT] {
            let (disk, _) = one_with(&path, max_data, setup);
            assert!(!read_disk(&disk, &out, true).unwrap(), "{extension}");
            let got = std::fs::read(&out).unwrap();
            assert_eq!(got.len(), size as usize + sectors, "{extension}");
            // 23 is a data block's checksum and 21 a track without a sync.
            let mut want = vec![1; sectors];
            want[l.track(2).unwrap().first as usize + 3] = 5;
            want[sectors - 1] = 5;
            let blank = l.track(5).unwrap();
            want[blank.first as usize..][..blank.sectors as usize].fill(3);
            assert_eq!(got[size as usize..], want, "{extension}");
        }
        // It is written back without them.
        let (disk, _) = model(&path, drive_model);
        assert!(write_disk(&disk, &out, true, true).unwrap(), "{extension}");
        assert_eq!(std::fs::read(&path).unwrap(), std::fs::read(&out).unwrap()[..size as usize], "{extension}");
        // A disk without errors has none, whatever the file had.
        assert!(read_disk(&disk, &out, true).unwrap(), "{extension}");
        assert_eq!(std::fs::metadata(&out).unwrap().len(), size, "{extension}");
        // The file commands work on an image with them.
        assert!(Session::open(Arc::new(Disk::new(Box::new(FileBackend::open(&out).unwrap())))).is_ok(), "{extension}");
    }
}

/// The codes in VICE's manual and Peter Schepers's description of D64 files.
#[test]
fn error_codes() {
    let code = |error| Unread { sector: 0, error }.code();
    for (dos, want) in [(20, 2), (21, 3), (22, 4), (23, 5), (24, 6), (25, 7), (26, 8), (27, 9), (28, 10), (29, 11), (74, 15)] {
        assert_eq!(code(Some(dos)), want, "{dos}");
    }
    assert_eq!(code(None), 15, "no reply from the drive");
}

#[test]
fn a_40_track_image_is_not_written_to_a_disk() {
    let old = d64(140, "OLD", b"OL");
    let path = file("cbm-40.d64", &old);
    let (disk, _) = one(&path, |_| {});
    for size in [196_608, 197_376] {
        let image = file("cbm-40-new.d64", &vec![1; size]);
        let e = write_disk(&disk, &image, true, false).unwrap_err();
        assert!(e.ends_with("cbm-40-new.d64: size must be 174848 or 175531 bytes"), "{e}");
    }
    assert_eq!(std::fs::read(&path).unwrap(), old);
}

/// `validate` on a drive, for each kind of disk.
#[test]
fn validates_the_disk_in_a_drive() {
    #[derive(Parser)]
    #[command(no_binary_name = true)]
    struct Line {
        #[command(subcommand)]
        command: FileCommand,
    }
    for (drive_model, size, extension) in MODELS {
        let path = file(&format!("cbm-validate.{extension}"), &vec![0; size as usize]);
        let local = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
        assert!(format(&local, Some(&path), named("Mine"), false, true).unwrap());
        let empty = std::fs::read(&path).unwrap();
        let f = file("cbm-validate.prg", &bytes(3000, 1));
        let run = |disk: &Arc<Disk>, line: &str| {
            let words = line.split(' ');
            Session::open(disk.clone()).unwrap().run(&Line::try_parse_from(words).unwrap().command)
        };
        run(&local, &format!("put {} 8:notes", f.display())).unwrap();
        let mut b = std::fs::read(&path).unwrap();
        let at = if size == cbm::D81 { 0x61800 + 3 * 256 } else { HEADER + 256 };
        assert_eq!(b[at + 2], 0x82);
        b[at + 2] = 0x02;
        std::fs::write(&path, &b).unwrap();
        let (locked, _) = one_with(&path, TRACKS_FIT, |d| {
            d.model = drive_model;
            d.write_protected = true;
        });
        assert_eq!(run(&locked, "validate").unwrap_err(), "8: write-protected", "{extension}");
        assert!(std::fs::read(&path).unwrap() == b);
        let (disk, _) = model(&path, drive_model);
        run(&disk, "validate").unwrap();
        let got = std::fs::read(&path).unwrap();
        let header = if size == cbm::D81 { 0x61800..0x61800 + 3 * 256 } else { HEADER..HEADER + 256 };
        assert!(got[header.clone()] == empty[header], "{extension}: the map is an empty disk's");
        assert_eq!(got[at + 2], 0, "{extension}");
        if size == cbm::D71 {
            assert!(got[0x41000..0x41100] == empty[0x41000..0x41100]);
        }
    }
}

#[test]
fn a_stopped_validate_says_so() {
    if !alone("floppy::cbm_tests::a_stopped_validate_says_so") {
        return;
    }
    let src = d64(141, "STOP", b"ST");
    let path = file("cbm-validate-stop.d64", &src);
    let local = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
    assert!(format(&local, Some(&path), named("Mine"), false, true).unwrap());
    let before = std::fs::read(&path).unwrap();
    let (disk, _) = one(&path, |_| {});
    let mut s = Session::open(disk).unwrap();
    stop::request();
    assert_eq!(s.run(&FileCommand::Validate).unwrap_err(), "Validate aborted.");
    assert!(std::fs::read(&path).unwrap() == before);
}

/// A drive whose tracks the Disk Manager ROM formats, with an unformatted disk.
fn by_track(name: &str, drive_model: &'static str, setup: impl FnOnce(&mut Cbm)) -> (PathBuf, Arc<Disk>, Sim) {
    let path = file(name, &[0; 256]);
    let (disk, sim) = one_with(&path, TRACKS_FIT, |d| {
        d.model = drive_model;
        d.unformatted = true;
        d.formats_tracks = true;
        setup(d);
    });
    (path, disk, sim)
}

/// Fails if the drive's own format was used.
fn no_format_command(sim: &Sim) {
    assert!(!sim.commands().iter().any(|c| c.starts_with('N') && c.contains(',')), "{:?}", sim.commands());
}

fn with_id(name: &'static str) -> Options<'static> {
    Options { id: Some("a7"), ..named(name) }
}

/// The empty disk is the one the drive's own format makes, but for the contents of
/// its free sectors.
#[test]
fn formats_a_track_at_a_time() {
    for (drive_model, size, extension) in MODELS {
        let (path, disk, sim) = by_track(&format!("cbm-tracks.{extension}"), drive_model, |_| {});
        assert!(format(&disk, None, with_id("One"), false, true).unwrap(), "{extension}");
        no_format_command(&sim);
        let l = image::for_file(&path).unwrap().only_layout().unwrap();
        let tracks: Vec<u16> = l.tracks().iter().map(|t| t.number).collect();
        assert_eq!(sim.drive(0, |d| d.formatted.clone()), tracks, "{extension}");
        let mut want = vec![0; size as usize];
        for (n, data) in crate::fs::cbm::for_layout(&l).unwrap().empty(&l, b"ONE", *b"A7") {
            want[n as usize * 256..][..256].copy_from_slice(&data);
        }
        assert!(std::fs::read(&path).unwrap() == want, "{extension}");
        // The drive has the new disk's ID and its free sectors.
        assert_eq!(sim.commands().last().map(String::as_str), Some("I0"));
        assert!(Session::open(disk.clone()).is_ok(), "{extension}");
        assert_eq!(layout_of(&disk).unwrap().bytes(), size, "{extension}");
        // Over itself, with another ID.
        assert!(format(&disk, None, Options { id: Some("b8"), ..named("Two") }, false, true).unwrap());
        assert_eq!(volume::name(&disk).as_deref(), Some("TWO"), "{extension}");
        // A quick format is still the drive's own, and keeps the ID.
        assert!(format(&disk, None, named("Three"), true, true).unwrap());
        assert!(sim.commands().contains(&"N0:THREE".to_string()));
        let h = crate::fs::cbm::volume::header(&disk, &l, crate::fs::cbm::for_layout(&l).unwrap()).unwrap();
        assert_eq!(crate::fs::cbm::for_layout(&l).unwrap().id(&h), Some(*b"B8"), "{extension}");
    }
}

#[test]
fn formats_one_side_a_track_at_a_time() {
    let (_, disk, sim) = by_track("cbm-tracks-one.d71", cbm::D1571, |_| {});
    let options = Options { single_sided: true, ..with_id("Side") };
    assert!(format(&disk, None, options, false, true).unwrap());
    no_format_command(&sim);
    assert_eq!(sim.drive(0, |d| d.formatted.clone()), (1..=35).collect::<Vec<_>>());
    disk.media().unwrap();
    assert_eq!(layout_of(&disk).unwrap().kind, commodore::D1541);
    assert_eq!(volume::name(&disk).as_deref(), Some("SIDE"));
}

/// The error without the time it took.
fn untimed(e: String) -> String {
    let (before, after) = e.split_once(" after ").unwrap();
    let (_, rest) = after.split_once(" ms").unwrap();
    format!("{before} after N ms{rest}")
}

#[test]
fn a_format_stops_at_a_track_that_fails() {
    let failed = "\nFormat failed. Drive 8 may be partially erased.";
    for (track, bad, want) in [
        (17, true, "8: track 17: write failed after N ms: 21,READ ERROR,17,00"),
        (17, false, "8: track 17: write failed after N ms"),
        (1, true, "8: track 1: write failed after N ms: 21,READ ERROR,01,00"),
        (18, true, "8: track 18: write failed after N ms: 21,READ ERROR,18,00"),
    ] {
        let (_, disk, sim) = by_track("cbm-tracks-bad.d64", cbm::D1541, |d| {
            *(if bad { &mut d.bad_tracks } else { &mut d.weak_tracks }) = [track].into();
        });
        let e = format(&disk, None, with_id("X"), false, true).unwrap_err();
        assert_eq!(untimed(e), format!("{want}{failed}"));
        // Track 18 is tried only when no track has worked.
        let formatted = sim.drive(0, |d| d.formatted.clone());
        let want: Vec<u16> = if track == 1 { vec![1, 18] } else { (1..=track as u16).collect() };
        assert_eq!(formatted, want);
    }
}

#[test]
fn a_test_goes_on_after_a_track_that_cannot_be_formatted() {
    // Track 1 is bad on a blank disk, so nothing on it can be read until another
    // track is formatted.
    let (_, disk, sim) = by_track("cbm-tracks-test.d64", cbm::D1541, |d| {
        d.bad_tracks = [1, 17].into();
        d.weak_tracks = [30].into();
        d.bad_read = [(5, 3)].into();
    });
    assert!(!test_floppy(&disk, 2, with_id("Tested"), true).unwrap());
    no_format_command(&sim);
    let formatted = sim.drive(0, |d| d.formatted.clone());
    let want: Vec<u16> = [1, 18].into_iter().chain((2..=35).filter(|&t| t != 18)).collect();
    assert_eq!(formatted, want, "track 18 is formatted once");
    let l = layout_of(&disk).unwrap();
    let bad = crate::fs::cbm::volume::format_for_test(&disk, &l, crate::fs::cbm::for_layout(&l).unwrap(), *b"A7").unwrap();
    assert_eq!(bad, [0, 16, 29]);
    let mut found = Findings::new();
    bad.iter().for_each(|&n| add(&mut found, (n, FORMAT), 0, Some("format failed".into())));
    sim.seen.lock().unwrap().clear();
    let t = test_tracks(&disk, &l, 1, found, &Skipped::default(), &mut Status { tty: false, width: 0 });
    t.result.unwrap();
    assert_eq!(
        report("8", &l, &t.found),
        [
            "8: failed",
            "Track 1: format failed",
            "Track 5: sector 3 unreadable (pass 1)",
            "Track 17: format failed",
            "Track 30: format failed",
        ]
    );
    assert_eq!(sim.count(crate::codes::WRITE_TEST_PATTERN), 32, "the tracks that failed are left out");
    assert_eq!(sim.count(crate::codes::VERIFY_TEST_PATTERN), 32);
}

#[test]
fn a_test_formats_a_track_at_a_time() {
    for (drive_model, size, extension) in MODELS {
        let (path, disk, sim) = by_track(&format!("cbm-tracks-pass.{extension}"), drive_model, |_| {});
        assert!(test_floppy(&disk, 1, with_id("Tested"), true).unwrap(), "{extension}");
        no_format_command(&sim);
        assert_eq!(volume::name(&disk).as_deref(), Some("TESTED"), "{extension}");
        assert_eq!(std::fs::metadata(&path).unwrap().len(), size, "{extension}");
        // Every track has the pattern, the second side's included.
        let l = layout_of(&disk).unwrap();
        assert_eq!(l.bytes(), size, "{extension}");
        let last = l.tracks().last().unwrap();
        let p = pattern(l.tracks().len() - 1, l.tracks().len(), 0);
        let got = std::fs::read(&path).unwrap();
        assert_eq!(got[last.offset as usize..][..256], sim::random_pattern(p.seed, p.mask, 256), "{extension}");
    }
}

/// A two-sided disk with a bad track on the second side.
#[test]
fn a_test_of_a_1571_disk_with_a_bad_track() {
    let (_, disk, _) = by_track("cbm-tracks-1571.d71", cbm::D1571, |d| d.bad_tracks = [1, 53].into());
    let l = layout_to_format(&disk, false).unwrap();
    assert_eq!(l.tracks().len(), 70);
    let f = crate::fs::cbm::for_layout(&l).unwrap();
    assert_eq!(crate::fs::cbm::volume::format_for_test(&disk, &l, f, *b"A7").unwrap(), [0, 52]);
    let mut found = Findings::new();
    [0, 52].iter().for_each(|&n| add(&mut found, (n, FORMAT), 0, Some("format failed".into())));
    let t = test_tracks(&disk, &l, 1, found, &Skipped::default(), &mut Status { tty: false, width: 0 });
    t.result.unwrap();
    assert_eq!(report("8", &l, &t.found), ["8: failed", "Track 1: format failed", "Track 53: format failed"]);
}

#[test]
fn a_format_without_a_disk() {
    let run = |disk: &Arc<Disk>, test: bool| match test {
        true => test_floppy(disk, 1, with_id("X"), true).unwrap_err(),
        false => format(disk, None, with_id("X"), false, true).unwrap_err(),
    };
    for (test, end) in [(false, "Format failed. Drive 8 may be partially erased."), (true, "Test failed. Drive 8 may be partially erased.")] {
        // Nothing can be read, so track 18 is formatted before it is decided.
        let (_, disk, sim) = by_track("cbm-tracks-none.d64", cbm::D1541, |d| d.disk = None);
        assert_eq!(run(&disk, test), format!("8: disk missing or unreadable: 21,READ ERROR,18,00\n{end}"));
        assert_eq!(sim.drive(0, |d| d.formatted.clone()), [1, 18]);
        // Taken out part way. Track 6 worked, so it is read.
        let (_, disk, sim) = by_track("cbm-tracks-out.d64", cbm::D1541, |d| d.remove_after = Some(6));
        assert_eq!(run(&disk, test), format!("8: disk missing or unreadable: 21,READ ERROR,06,00\n{end}"));
        assert_eq!(sim.drive(0, |d| d.formatted.clone()), (1..=7).collect::<Vec<_>>());
        // After track 1 failed and track 18 worked.
        let (_, disk, _) = by_track("cbm-tracks-out18.d64", cbm::D1541, |d| {
            d.bad_tracks = [1].into();
            d.remove_after = Some(2);
        });
        let want = match test {
            true => format!("8: disk missing or unreadable: 21,READ ERROR,18,00\n{end}"),
            false => format!("8: track 1: write failed after N ms: 21,READ ERROR,01,00\n{end}"),
        };
        let e = run(&disk, test);
        assert_eq!(if test { e } else { untimed(e) }, want);
        // A 1581 detects that it has no disk.
        let (_, disk, _) = by_track("cbm-tracks-out.d81", cbm::D1581, |d| d.remove_after = Some(3));
        assert_eq!(run(&disk, test), format!("8: no disk\n{end}"));
    }
}

#[test]
fn a_protected_disk_is_not_formatted_a_track_at_a_time() {
    let (_, disk, sim) = by_track("cbm-tracks-protected.d64", cbm::D1541, |d| d.write_protected = true);
    assert_eq!(format(&disk, None, with_id("X"), false, true).unwrap_err(), "8: write-protected");
    assert_eq!(test_floppy(&disk, 1, with_id("X"), true).unwrap_err(), "8: write-protected");
    assert!(sim.drive(0, |d| d.formatted.is_empty()));
    // Protected after the check.
    let e = disk.raw(|b| b.format_track(&commodore::d1541().tracks()[0], *b"A7")).unwrap_err();
    assert_eq!(Fault::of(&e), Some(Fault::WriteProtected));
    assert_eq!(fail(&disk, &e), "8: write-protected");
}

/// The disk of a drive without FORMAT_TRACK is formatted by the drive.
#[test]
fn a_drive_without_format_track_formats_its_own_disk() {
    let path = file("cbm-tracks-dos.d64", &[0; 256]);
    let (disk, sim) = one(&path, |d| d.unformatted = true);
    assert!(format(&disk, None, with_id("Own"), false, true).unwrap());
    assert!(test_floppy(&disk, 1, with_id("Own"), true).unwrap());
    let commands = sim.commands();
    assert!(commands.contains(&"N0:OWN,A7".into()) && commands.contains(&"N0:TEST,A7".into()), "{commands:?}");
    assert!(sim.drive(0, |d| d.formatted.is_empty()));
    assert_eq!(sim.count(crate::codes::FORMAT_TRACK), 0);
}

#[test]
fn a_stopped_format_by_track_says_so() {
    if !alone("floppy::cbm_tests::a_stopped_format_by_track_says_so") {
        return;
    }
    for test in [false, true] {
        let path = file("cbm-tracks-stop.d64", &[0; 256]);
        let mut d = drive(&path);
        d.unformatted = true;
        d.formats_tracks = true;
        let mut formats = 0;
        let (c, sim) = start(vec![d], TRACKS_FIT, move |r| {
            formats += (r.message_type == crate::codes::FORMAT_TRACK) as u32;
            if formats == 5 {
                stop::request();
            }
            vec![]
        });
        let disk = disk(c.drive("8").unwrap());
        let (r, want) = match test {
            true => (test_floppy(&disk, 1, with_id("X"), true), "Test aborted. Drive 8 may be partially erased."),
            false => (format(&disk, None, with_id("X"), false, true), "Format aborted. Drive 8 may be partially erased."),
        };
        assert_eq!(r.unwrap_err(), want);
        assert_eq!(sim.drive(0, |d| d.formatted.len()), 5);
        stop::clear();
    }
}

/// The drive's DOS finds the new ID for the other tracks, and the header isn't
/// written.
#[test]
fn a_test_of_a_disk_whose_directory_track_fails() {
    for bad in [true, false] {
        let (_, disk, sim) = by_track("cbm-tracks-18.d64", cbm::D1541, |d| {
            *(if bad { &mut d.bad_tracks } else { &mut d.weak_tracks }) = [18].into();
        });
        let l = layout_of(&disk).unwrap();
        let f = crate::fs::cbm::for_layout(&l).unwrap();
        assert_eq!(crate::fs::cbm::volume::format_for_test(&disk, &l, f, *b"A7").unwrap(), [17]);
        assert_eq!(sim.count(WRITE), 0);
        let mut found = Findings::new();
        add(&mut found, (17, FORMAT), 0, Some("format failed".into()));
        let t = test_tracks(&disk, &l, 1, found, &Skipped::default(), &mut Status { tty: false, width: 0 });
        t.result.unwrap();
        assert_eq!(report("8", &l, &t.found), ["8: failed", "Track 18: format failed"]);
    }
}

/// The drive's DOS can't reach the second side then, so nothing is tested.
#[test]
fn a_test_of_a_1571_disk_whose_directory_track_fails_stops() {
    let run = |bad: &[u8], single_sided: bool| {
        let (_, disk, sim) = by_track("cbm-tracks-1571-18.d71", cbm::D1571, |d| d.bad_tracks = bad.iter().copied().collect());
        assert!(!test_floppy(&disk, 1, Options { single_sided, ..with_id("X") }, true).unwrap());
        (sim.drive(0, |d| d.formatted.len()), sim.count(crate::codes::VERIFY_TEST_PATTERN))
    };
    assert_eq!(run(&[18, 53], false), (70, 0));
    assert_eq!(run(&[53], false), (70, 69));
    assert_eq!(run(&[18], true), (35, 34));
}

/// A copy's destination is formatted by the Disk Manager ROM where it can be.
#[test]
fn formats_the_destination_a_track_at_a_time() {
    for (drive_model, size, extension) in MODELS {
        let source = file(&format!("cbm-jj3-source.{extension}"), &vec![0; size as usize]);
        let local = Arc::new(Disk::new(Box::new(FileBackend::open(&source).unwrap())));
        let own = Options { id: Some("q9"), ..named("Mine") };
        assert!(format(&local, Some(&source), own, false, true).unwrap());
        let src = std::fs::read(&source).unwrap();
        let tracks = image::for_file(&source).unwrap().only_layout().unwrap().tracks().len();

        let (path, disk, sim) = by_track(&format!("cbm-jj3-write.{extension}"), drive_model, |_| {});
        assert!(write_disk(&disk, &source, true, true).unwrap(), "{extension}");
        no_format_command(&sim);
        assert_eq!(sim.drive(0, |d| d.formatted.len()), tracks, "{extension}");
        assert!(sim.drive(0, |d| d.track_ids.values().all(|id| id == b"Q9")), "{extension}");
        assert!(std::fs::read(&path).unwrap() == src, "{extension}");

        let path = file(&format!("cbm-jj3-copy.{extension}"), &[0; 256]);
        let to = Cbm { model: drive_model, unformatted: true, formats_tracks: true, ..drive(&path) };
        let (from, to, sim) = two(Cbm { model: drive_model, ..drive(&source) }, to);
        assert!(copy(&from, Some(&to), true, no_swap).unwrap(), "{extension}");
        assert_eq!(sim.drive(1, |d| d.formatted.len()), tracks, "{extension}");
        assert!(sim.drive(1, |d| d.commands.iter().all(|c| !c.starts_with('N'))), "{extension}");
        assert!(std::fs::read(&path).unwrap() == src, "{extension}");
    }
    // A track that can't be formatted ends it, as when the drive formats.
    let (_, disk, sim) = by_track("cbm-jj3-bad.d64", cbm::D1541, |d| d.bad_tracks = [9].into());
    let image = file("cbm-jj3-image.d64", &d64(190, "NEW", b"NW"));
    let e = write_disk(&disk, &image, true, false).unwrap_err();
    assert_eq!(untimed(e), "8: track 9: write failed after N ms: 21,READ ERROR,09,00\nFormat failed. Drive 8 may be partially erased.");
    assert_eq!(sim.count(WRITE), 0);
}

const FORTY: usize = 196_608;

/// The image of a 40-track disk.
fn forty(seed: u32, name: &str, id: &[u8; 2]) -> Vec<u8> {
    let mut d = d64(seed, name, id);
    d.extend(bytes(FORTY - D64, seed + 1));
    d
}

/// A 1541 whose cylinders the Disk Manager ROM accesses without the DOS.
fn with_cylinders(path: &PathBuf, cylinders: u16) -> Cbm {
    Cbm {
        cylinders,
        formats_tracks: cylinders > 0,
        ..drive(path)
    }
}

fn in_drive(d: Cbm) -> (Arc<Disk>, Sim) {
    let (c, sim) = start(vec![d], TRACKS_FIT, |_| vec![]);
    (disk(c.drive("8").unwrap()), sim)
}

#[test]
fn reads_a_40_track_disk() {
    let src = forty(150, "FORTY", b"FT");
    let path = file("cbm-40-read.d64", &src);
    let out = file("cbm-40-read-out.d64", b"");
    let read = |setup: &dyn Fn(&mut Cbm), cylinders: u16| {
        let mut d = with_cylinders(&path, cylinders);
        setup(&mut d);
        let (disk, _) = in_drive(d);
        (read_disk(&disk, &out, true).unwrap(), std::fs::read(&out).unwrap())
    };
    for cylinders in [40, 42] {
        assert!(read(&|_| {}, cylinders) == (true, src.clone()));
    }
    // The drive's DOS has 35.
    for cylinders in [0, 35] {
        assert!(read(&|_| {}, cylinders) == (true, src[..D64].to_vec()));
    }
    // One sector of track 36 is enough.
    let (ok, got) = read(&|d| d.bad_read = (1..17).map(|s| (36, s)).chain([(40, 2)]).collect(), 40);
    assert!(!ok);
    assert_eq!(got.len(), 197_376);
    assert_eq!(got[..D64 + 256], src[..D64 + 256]);
    let errors: Vec<usize> = (0..768).filter(|n| got[FORTY + n] != 1).collect();
    assert_eq!(errors, (684..700).chain([753]).collect::<Vec<_>>());
    assert_eq!(got[FORTY + 684], 5);
}

/// The disk is read as a drive's DOS reads it when nothing on track 36 can be read.
#[test]
fn reads_a_35_track_disk_in_a_drive_with_40_cylinders() {
    let src = d64(152, "SHORT", b"SH");
    let path = file("cbm-35-read.d64", &src);
    let out = file("cbm-35-read-out.d64", b"");
    let (disk, sim) = in_drive(with_cylinders(&path, 40));
    assert!(read_disk(&disk, &out, true).unwrap());
    assert!(std::fs::read(&out).unwrap() == src);
    assert!(sim.drive(0, |d| d.formatted.is_empty()));
    assert_eq!(layout_of(&disk).unwrap().tracks().len(), 35);
}

#[test]
fn writes_a_40_track_image() {
    let new = forty(154, "NEW", b"NW");
    let image = file("cbm-40-write-new.d64", &[&new[..], &[5; 768]].concat());
    // Tracks 36 to 40 are formatted when they can't be read, with the ID in the
    // disk's sectors, which its header doesn't have.
    let path = file("cbm-40-write.d64", &d64(156, "OLD", b"OL"));
    let (disk, sim) = in_drive(Cbm { sector_id: Some(*b"ZQ"), ..with_cylinders(&path, 40) });
    assert!(write_disk(&disk, &image, true, true).unwrap());
    assert!(std::fs::read(&path).unwrap() == new);
    assert_eq!(sim.drive(0, |d| d.formatted.clone()), [36, 37, 38, 39, 40]);
    assert_eq!(sim.drive(0, |d| d.track_ids.values().copied().collect::<Vec<_>>()), [*b"ZQ"; 5]);

    // Only the ones that can't.
    let path = file("cbm-40-over.d64", &forty(158, "OLD", b"OL"));
    let (disk, sim) = in_drive(Cbm { bad_read: [(38, 4)].into(), ..with_cylinders(&path, 40) });
    assert!(write_disk(&disk, &image, true, false).unwrap());
    assert!(std::fs::read(&path).unwrap() == new);
    assert_eq!(sim.drive(0, |d| d.formatted.clone()), [38]);

    // An unformatted disk gets the image's ID.
    let path = file("cbm-40-blank.d64", &[0; 256]);
    let (disk, sim) = in_drive(Cbm { unformatted: true, ..with_cylinders(&path, 40) });
    assert!(write_disk(&disk, &image, true, true).unwrap());
    assert!(std::fs::read(&path).unwrap() == new);
    no_format_command(&sim);
    assert_eq!(sim.drive(0, |d| d.formatted.clone()), (1..=40).collect::<Vec<_>>());
    assert_eq!(sim.drive(0, |d| d.track_ids.values().copied().collect::<Vec<_>>()), [*b"NW"; 40]);

    // A track that can't be formatted isn't written.
    let path = file("cbm-40-badtrack.d64", &d64(160, "OLD", b"OL"));
    let (disk, _) = in_drive(Cbm { bad_tracks: [39].into(), ..with_cylinders(&path, 40) });
    assert!(!write_disk(&disk, &image, true, false).unwrap());
    let got = std::fs::read(&path).unwrap();
    let at = commodore::d1541_40().track(39).unwrap().offset as usize;
    assert!(got[..at] == new[..at] && got[at + 17 * 256..] == new[at + 17 * 256..] && got[at..][..256] == [0; 256]);
}

#[test]
fn a_35_track_image_in_a_drive_with_40_cylinders() {
    let new = d64(162, "NEW", b"NW");
    let image = file("cbm-35-write-new.d64", &new);
    let path = file("cbm-35-write.d64", &d64(164, "OLD", b"OL"));
    let (disk, sim) = in_drive(with_cylinders(&path, 40));
    assert!(write_disk(&disk, &image, true, true).unwrap());
    assert!(std::fs::read(&path).unwrap() == new);
    assert!(sim.drive(0, |d| d.formatted.is_empty()));
}

#[test]
fn a_40_track_image_needs_40_cylinders() {
    let old = d64(166, "OLD", b"OL");
    let path = file("cbm-40-dos.d64", &old);
    let image = file("cbm-40-dos-new.d64", &forty(168, "NEW", b"NW"));
    for (cylinders, drive_model) in [(0, cbm::D1541), (35, cbm::D1541), (40, cbm::D1571)] {
        let (disk, _) = in_drive(Cbm { model: drive_model, ..with_cylinders(&path, cylinders) });
        let e = write_disk(&disk, &image, true, false).unwrap_err();
        assert!(e.ends_with("cbm-40-dos-new.d64: size must be 174848 or 175531 bytes"), "{e}");
    }
    assert!(std::fs::read(&path).unwrap() == old);
}

/// Five tracks would be left out of the copy.
#[test]
fn a_40_track_disk_needs_a_40_track_drive() {
    let a = file("cbm-40-need-a.d64", &forty(174, "SOURCE", b"SC"));
    let old = d64(176, "DEST", b"DS");
    let b = file("cbm-40-need-b.d64", &old);
    for (cylinders, drive_model) in [(0, cbm::D1541), (35, cbm::D1541), (40, cbm::D1571)] {
        let to = Cbm { model: drive_model, ..with_cylinders(&b, cylinders) };
        let (from, to, sim) = two(with_cylinders(&a, 40), to);
        let want = "9: maximum 35 tracks in this drive. The disk in drive 8 has 40";
        assert_eq!(copy(&from, Some(&to), true, no_swap).unwrap_err(), want);
        assert!(std::fs::read(&b).unwrap() == old);
        assert!(sim.drive(1, |d| d.formatted.is_empty() && d.writes.is_empty()));
    }
}

#[test]
fn copies_a_40_track_disk() {
    let src = forty(170, "SOURCE", b"SC");
    let a = file("cbm-40-copy-a.d64", &src);
    let b = file("cbm-40-copy-b.d64", b"");
    let copied = |from: u16, to: u16, disk: &[u8]| {
        std::fs::write(&a, disk).unwrap();
        std::fs::write(&b, d64(172, "DEST", b"DS")).unwrap();
        let (from, to, sim) = two(with_cylinders(&a, from), with_cylinders(&b, to));
        assert!(copy(&from, Some(&to), true, no_swap).unwrap());
        (std::fs::read(&b).unwrap(), sim.drive(1, |d| d.formatted.clone()))
    };
    let (got, formatted) = copied(40, 40, &src);
    assert!(got == src);
    assert_eq!(formatted, [36, 37, 38, 39, 40]);
    // A disk with 35, and a drive whose DOS is used.
    for (from, to, disk) in [(40, 40, &src[..D64]), (40, 0, &src[..D64]), (0, 40, &src[..]), (0, 0, &src[..])] {
        let (got, formatted) = copied(from, to, disk);
        assert!(got == src[..D64], "{from} {to}");
        assert!(formatted.is_empty());
    }

    // In one drive.
    std::fs::write(&b, d64(174, "DEST", b"DS")).unwrap();
    let (disk, sim) = in_drive(with_cylinders(&a, 40));
    std::fs::write(&a, &src).unwrap();
    let done = copy(&disk, None, true, || {
        sim.drive(0, |d| d.insert(Some(open(&b))));
        Ok(())
    });
    assert!(done.unwrap());
    assert!(std::fs::read(&b).unwrap() == src);
}

#[test]
fn a_stopped_40_track_write_says_so() {
    if !alone("floppy::cbm_tests::a_stopped_40_track_write_says_so") {
        return;
    }
    let path = file("cbm-40-stop.d64", &d64(176, "OLD", b"OL"));
    let image = file("cbm-40-stop-new.d64", &forty(178, "NEW", b"NW"));
    let (c, _) = start(vec![with_cylinders(&path, 40)], TRACKS_FIT, |r| {
        if r.message_type == crate::codes::FORMAT_TRACK {
            stop::request();
        }
        vec![]
    });
    let disk = disk(c.drive("8").unwrap());
    let e = write_disk(&disk, &image, true, false).unwrap_err();
    assert_eq!(e, "Write aborted. Drive 8 partially written.");
}

/// The drive is in each message once, when the disk is changed after it was opened.
#[test]
fn a_disk_that_cannot_be_used_after_a_change() {
    let good = file("cbm-change-good.d64", &d64(180, "GOOD", b"GD"));
    let mut other = d64(181, "OTHER", b"OT");
    other[HEADER..HEADER + 4].fill(0xEE);
    let other = file("cbm-change-other.d64", &other);
    for (unformatted, want) in [(false, "8: unknown disk"), (true, "8: disk missing or unreadable: 21,READ ERROR,18,00")] {
        let change = |sim: &Sim| {
            sim.drive(0, |d| {
                d.insert(Some(open(&other)));
                d.unformatted = unformatted;
            })
        };
        let (disk, sim) = one(&good, |d| d.model = cbm::SD2IEC);
        let mut s = Session::open(disk).unwrap();
        change(&sim);
        assert_eq!(s.refresh().unwrap_err(), want);
        // At the check before a disk is written, and when the disks are swapped.
        let (disk, sim) = one(&good, |d| d.model = cbm::SD2IEC);
        disk.media().unwrap();
        change(&sim);
        assert_eq!(check_writable(&disk).unwrap_err(), want);
        let l = commodore::d1541();
        assert_eq!(swap(&disk, &l, Some(&[0; 256]), || Ok(())).unwrap_err(), want);
    }
}

/// An error of a drive that isn't one of the client's models is the drive's
/// own.
#[test]
fn an_unknown_drive_with_another_dos_version() {
    let mut old = d64(182, "OLD", b"OL");
    old[HEADER + 2] = 0x55;
    let path = file("cbm-sd2iec-version.d64", &old);
    let source = file("cbm-sd2iec-source.d64", &d64(183, "SOURCE", b"SC"));
    let sd2iec = |path| Cbm { model: cbm::SD2IEC, checks_version: true, ..drive(path) };
    // The client recognises a disk by its version, so this one is changed later.
    let (from, to, sim) = two(sd2iec(&source), sd2iec(&source));
    disk_changed_to(&sim, 1, &path);
    let e = copy_tracks(&from, &to, &commodore::d1541()).unwrap_err();
    assert_eq!(e, "9: 73,SD2IEC V1.0.0ATMEGA1284P-24,01,00\nDrive 9 partially written.");
    let (disk, sim) = one(&source, |d| d.model = cbm::SD2IEC);
    disk_changed_to(&sim, 0, &path);
    let f = crate::fs::cbm::for_layout(&commodore::d1541()).unwrap();
    let v = Volume::new(&commodore::d1541(), named("Quick")).unwrap();
    assert_eq!(v.write(&disk, &f.layout().unwrap()).unwrap_err(), "8: 73,SD2IEC V1.0.0ATMEGA1284P-24,18,00");
}

/// Puts a disk in a drive, which reads it.
fn disk_changed_to(sim: &Sim, n: usize, path: &PathBuf) {
    sim.drive(n, |d| {
        d.insert(Some(open(path)));
        d.command(b"I0");
    });
}

/// With no disk in the drive the kind of disk isn't known.
#[test]
fn an_option_without_a_disk_in_the_drive() {
    let path = file("cbm-option-none.d64", &d64(184, "X", b"XX"));
    let (disk, _) = one(&path, |d| d.disk = None);
    let mut s = Session::open_shell(disk).unwrap();
    for line in ["get --pc64 8:x", "type --to-ascii 8:x", "put --file-type seq x 8:", "put --to-petscii x 8:", "mkdir --blocks 120 8:x", "validate"] {
        let e = s.run(&Line::try_parse_from(line.split(' ')).unwrap().command).unwrap_err();
        assert_eq!(e, "8: disk missing or unreadable: 21,READ ERROR,18,00", "{line}");
    }
}

/// A drive's number alone would read as a count.
#[test]
fn a_drive_in_a_question() {
    let path = file("cbm-question.d64", &d64(186, "GAMES", b"GM"));
    let (disk, _) = one(&path, |_| {});
    assert_eq!(describe(&disk, true), "drive 8 (Volume: GAMES)");
    assert_eq!(describe(&disk, false), "drive 8");
    let image = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
    assert_eq!(in_sentence(&image, "game.d64"), "game.d64");
}

/// A unit with two drives, with a disk in each.
fn dual(first: &PathBuf, second: &PathBuf) -> Cbm {
    let second = Cbm { model: cbm::D4040, number: 1, ..drive(second) };
    Cbm { model: cbm::D4040, second: Some(Box::new(second)), ..drive(first) }
}

/// A bus with units of both kinds: 8 and 10 have two drives, and 9 has one. The disks
/// are 8:0's, 8:1's, 9's, 10:0's and 10:1's.
fn mixed_bus(name: &str) -> (Connection, Sim, Vec<PathBuf>) {
    let disks: Vec<PathBuf> = (0..5)
        .map(|n| {
            let path = file(&format!("cbm-dual-{name}-{n}.d64"), b"");
            std::fs::remove_file(&path).unwrap();
            let options = Options { name: Some(["A", "B", "C", "D", "E"][n]), id: Some("ID"), ..Options::default() };
            assert!(create_image(&path, &commodore::d1541(), options, true).unwrap());
            path
        })
        .collect();
    let (c, sim) = start(vec![dual(&disks[0], &disks[1]), drive(&disks[2]), dual(&disks[3], &disks[4])], 256, |_| vec![]);
    c.session().unwrap();
    (c, sim, disks)
}

/// Whether a drive has read or written its disk, or had a command for it. A read of the
/// unit's memory is with the commands of drive 0.
fn used(sim: &Sim, unit: usize, number: u8) -> bool {
    sim.drive(unit, |d| {
        let d = d.drive(number).unwrap();
        let commands = d.commands.iter().any(|c| !c.starts_with("M-R"));
        commands || !(d.reads.is_empty() && d.writes.is_empty())
    })
}

fn contents(disks: &[PathBuf]) -> Vec<Vec<u8>> {
    disks.iter().map(|d| std::fs::read(d).unwrap()).collect()
}

fn run_file(s: &mut Session, line: &str) -> Result<(), String> {
    s.run(&Line::try_parse_from(line.split(' ')).unwrap().command)
}

#[test]
fn a_unit_with_two_drives_requires_the_drives_number() {
    let (c, sim, _) = mixed_bus("names");
    for (name, want) in [
        ("8", "8: dual drive. Use 8:0 or 8:1"),
        ("10", "10: dual drive. Use 10:0 or 10:1"),
        ("9:0", "9:0: not detected\nDetected drives: 8:0, 8:1, 9, 10:0, 10:1"),
        ("9:1", "9:1: not detected\nDetected drives: 8:0, 8:1, 9, 10:0, 10:1"),
        ("11:1", "11:1: not detected\nDetected drives: 8:0, 8:1, 9, 10:0, 10:1"),
        ("11", "11: not detected\nDetected drives: 8:0, 8:1, 9, 10:0, 10:1"),
    ] {
        assert_eq!(c.pair(name, name, None).err().unwrap().to_string(), want);
    }
    for unit in [0, 2] {
        for number in [0, 1] {
            assert!(!used(&sim, unit, number), "{unit}:{number}");
        }
    }
    for (name, volume) in [("8:0", "A"), ("8:1", "B"), ("9", "C"), ("10:0", "D"), ("10:1", "E")] {
        let d = disk(c.pair(name, name, None).unwrap().0);
        assert_eq!(volume::name(&d).as_deref(), Some(volume), "{name}");
        assert_eq!(floppy_name(&d), name);
    }
}

/// Nothing is read when a path has the unit's name without the drive's number.
#[test]
fn a_path_requires_the_drives_number() {
    let (c, sim, _) = mixed_bus("paths");
    let e = |name: &str, line: &str| {
        let (from, to) = line.split_once(' ').unwrap();
        c.pair(name, name, Some([from, to])).err().map(|e| e.to_string())
    };
    for line in ["8: 8:0:X", "8:0:X 8:GAME", "8:B* 8:0:", "8:2:X 8:0:", "8:10 8:0:"] {
        assert_eq!(e("8:0", line).as_deref(), Some("8: dual drive. Use 8:0 or 8:1"), "{line}");
    }
    // The second drive's, before the first reads its disk.
    for (from, to, files) in [("8:0", "10", None), ("9", "8", None), ("8:1", "10:1", Some(["8:1:X", "10:"])), ("8:1", "8:0", Some(["8:X", "8:0:"]))] {
        let e = c.pair(from, to, files).err().unwrap().to_string();
        assert!(e.ends_with(": dual drive. Use 8:0 or 8:1") || e.ends_with(": dual drive. Use 10:0 or 10:1"), "{e}");
    }
    for (unit, number) in [(0, 0), (0, 1), (1, 0), (2, 0), (2, 1)] {
        assert!(!used(&sim, unit, number), "{unit}:{number}");
    }
    for line in ["8:0:X 8:0:", "GAME 8:0", "8:0:1 X"] {
        assert_eq!(e("8:0", line), None, "{line}");
    }
    // On a unit with one drive it is a file.
    assert_eq!(e("9", "9:1 9:0:X"), None);
}

#[test]
fn files_on_a_unit_with_two_drives() {
    let (c, _, disks) = mixed_bus("files");
    let session = |name: &str| Session::open(disk(c.pair(name, name, None).unwrap().0)).unwrap();
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp/cbm-dual-out");
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let game = file("game", b"game");
    let before = contents(&disks);
    let mut s = session("8:1");
    assert_eq!(s.prompt(), "8:1:> ");
    let put = |to: &str| format!("put {} {to}", game.display());
    run_file(&mut s, &put("8:1:GAME")).unwrap();
    run_file(&mut s, &put("8:1:1")).unwrap();
    run_file(&mut s, "cp 8:1:game 8:1:other").unwrap();
    run_file(&mut s, "mv 8:1:other b:third").unwrap();
    for line in ["ls 8:1", "ls 8:1:", "ls 8:1:g*", "type 8:1:1"] {
        run_file(&mut s, line).unwrap();
    }
    run_file(&mut s, &format!("get 8:1:GAME {}", dir.join("got").display())).unwrap();
    assert_eq!(std::fs::read(dir.join("got")).unwrap(), b"game");
    for (line, want) in [
        ("ls 8:", "8: dual drive. Use 8:0 or 8:1"),
        ("type 8:GAME", "8: dual drive. Use 8:0 or 8:1"),
        ("rm 8:G*", "8: dual drive. Use 8:0 or 8:1"),
        ("rm 8:1:none", "8:1:none: not found"),
        ("mkdir 8:1:D", "8:1: directories require a 1581 drive"),
        ("type 8:0:GAME", "8:0: no such device or volume"),
        ("type 9:GAME", "9: no such device or volume"),
        ("type GAME", "GAME: path must start with a device or volume name, for example 8:1:"),
    ] {
        assert_eq!(run_file(&mut s, line).unwrap_err(), want, "{line}");
    }
    // Only its own disk changed.
    let after = contents(&disks);
    for n in 0..5 {
        assert_eq!(after[n] != before[n], n == 1, "{n}");
    }
    // A file called 1, and the same on a unit with one drive.
    let mut nine = session("9");
    run_file(&mut nine, &put("9:1")).unwrap();
    run_file(&mut nine, "type 9:1").unwrap();
    // cp between the two drives.
    let args = |line: &str| match Line::try_parse_from(line.split_whitespace()).unwrap().command {
        FileCommand::Cp(a) => a,
        _ => unreachable!(),
    };
    for (from, to, line) in [("8:1", "8:0", "cp 8:1:GAME 8:0:"), ("8:1", "9", "cp 8:1:GAME 9:"), ("9", "10:1", "cp 9:1 10:1:1")] {
        let (a, b) = c.pair(from, to, Some(args(line).paths())).unwrap();
        let (mut a, mut b) = (Session::open(disk(a)).unwrap(), Session::open(disk(b.unwrap())).unwrap());
        b.copy_from(&mut a, &args(line)).unwrap();
    }
    run_file(&mut session("8:0"), "type 8:0:GAME").unwrap();
    run_file(&mut session("9"), "type 9:GAME").unwrap();
    run_file(&mut session("10:1"), "type 10:1:1").unwrap();
}

#[test]
fn copies_between_the_drives_of_a_unit() {
    for (from, to, source, dest) in [("8:0", "8:1", 0, 1), ("8:1", "8:0", 1, 0), ("8:1", "9", 1, 2), ("9", "10:1", 2, 4), ("8:0", "10:0", 0, 3)] {
        let (c, sim, disks) = mixed_bus("copy");
        for (n, d) in disks.iter().enumerate() {
            let mut b = std::fs::read(d).unwrap();
            b[..HEADER].copy_from_slice(&bytes(HEADER, 300 + n as u32));
            std::fs::write(d, b).unwrap();
        }
        let before = contents(&disks);
        let (a, b) = c.pair(from, to, None).unwrap();
        let (a, b) = (disk(a), disk(b.unwrap()));
        assert!(copy(&a, Some(&b), true, no_swap).unwrap(), "{from} {to}");
        let after = contents(&disks);
        for n in 0..5 {
            assert!(after[n] == before[if n == dest { source } else { n }], "{from} {to}: {n}");
        }
        assert!(sim.count(COPY_TRACK) > 0);
    }
}

#[test]
fn messages_of_a_drive_in_a_unit() {
    let (c, sim, disks) = mixed_bus("messages");
    let open = |name: &str| disk(c.pair(name, name, None).unwrap().0);
    let before = contents(&disks);
    let d = open("8:1");
    sim.drive(0, |u| u.drive(1).unwrap().bad_read = [(17, 5)].into());
    let out = file("cbm-dual-out.d64", b"");
    assert!(!read_disk(&d, &out, true).unwrap());
    assert!(contents(&disks) == before);
    // A write that fails is about the drive, and so is the disk it leaves.
    let image = file("cbm-dual-new.d64", &d64(310, "NEW", b"NW"));
    sim.drive(0, |u| u.drive(1).unwrap().write_protected = true);
    let e = write_disk(&open("8:1"), &image, true, false).unwrap_err();
    let want = "8:1: write-protected";
    assert_eq!(e, want);
    assert_eq!(copy(&open("8:0"), Some(&open("8:1")), true, no_swap).unwrap_err(), want);
    sim.drive(0, |u| u.drive(1).unwrap().write_protected = false);
    sim.drive(0, |u| u.drive(1).unwrap().disk = None);
    let e = write_disk(&d, &image, true, false).unwrap_err();
    assert!(e.starts_with("8:1: "), "{e}");
    assert!(contents(&disks) == before);
    // A full format, and a quick one, of each drive.
    let d = open("10:1");
    assert!(format(&d, None, named("Full"), false, true).unwrap());
    assert_eq!(volume::name(&d).as_deref(), Some("FULL"));
    assert!(format(&d, None, named("Quick"), true, true).unwrap());
    assert_eq!(volume::name(&open("10:1")).as_deref(), Some("QUICK"));
    assert!(test_floppy(&d, 1, named("Tested"), true).unwrap());
    assert_eq!(volume::name(&open("10:1")).as_deref(), Some("TESTED"));
    let after = contents(&disks);
    for n in 0..5 {
        assert_eq!(after[n] != before[n], n == 4, "{n}");
    }
}

/// The IEEE-488 drives, with the size and extension of their images, and whether a
/// unit has two.
const IEEE_488: [(&str, u64, &str, bool); 7] = [
    (cbm::D2040, cbm::D67, "d67", true),
    (cbm::D4040, cbm::D64, "d64", true),
    (cbm::D2031, cbm::D64, "d64", false),
    (cbm::D8050, cbm::D80, "d80", true),
    (cbm::D8250, cbm::D82, "d82", true),
    (cbm::D9060, cbm::D90_SMALL, "d90", false),
    (cbm::D9090, cbm::D90, "d90", false),
];

/// One of them as drive 8 with nothing on its disks, connected in a session.
fn ieee_488(name: &str, (model, _, extension, two): (&'static str, u64, &str, bool)) -> (Connection, Sim, Vec<PathBuf>) {
    let number = model.rsplit(' ').next().unwrap();
    let disks: Vec<PathBuf> = (0..2).map(|n| file(&format!("cbm-{name}-{number}-{n}.{extension}"), &[0; 256])).collect();
    let one = |n: usize| Cbm { model, number: n as u8, unformatted: true, ..drive(&disks[n]) };
    let d = Cbm { second: two.then(|| Box::new(one(1))), ..one(0) };
    let (c, sim) = start(vec![d], 65024, |_| vec![]);
    c.session().unwrap();
    (c, sim, disks)
}

fn opened(c: &Connection, name: &str) -> Arc<Disk> {
    disk(c.pair(name, name, None).unwrap().0)
}

/// An 8250 isn't quicker with a track in a request, so `put` has one for each of the file's
/// sectors, in their order, and `validate` one for each it reads. A 4040 is.
#[test]
fn an_8250_has_a_request_for_each_sector() {
    for (kind, together) in [(IEEE_488[1], true), (IEEE_488[4], false)] {
        let (c, sim, disks) = ieee_488("each", kind);
        let d = opened(&c, "8:0");
        assert!(format(&d, None, named("EACH"), false, true).unwrap());
        let mut s = Session::open(d).unwrap();
        let run = |s: &mut Session, line: String| s.run(&Line::try_parse_from(line.split(' ')).unwrap().command);
        let (before, first) = (sim.count(WRITE), sim.drive(0, |d| d.writes.len()));
        run(&mut s, format!("put {} 8:0:ONE", file("cbm-each.prg", &bytes(100 * 254, 3)).display())).unwrap();
        let writes = sim.drive(0, |d| d.writes[first..].to_vec());
        let data = std::fs::read(&disks[0]).unwrap();
        let l = commodore::by_kind(if together { commodore::D1541 } else { commodore::D8250 }).unwrap();
        let at = |(t, s): (u8, u8)| (l.track(t as u16).unwrap().first as usize + s as usize) * 256;
        let next = |&p: &(u8, u8)| (data[at(p)] != 0).then(|| (data[at(p)], data[at(p) + 1]));
        let entry = &data[at(if together { (18, 1) } else { (39, 1) })..];
        let chain: Vec<_> = std::iter::successors(Some((entry[3], entry[4])), next).collect();
        assert_eq!(chain.len(), 100);
        let requests = sim.count(WRITE) - before;
        if together {
            assert!(requests < 30, "{requests}");
        } else {
            assert_eq!(writes[..100], chain);
            assert_eq!(requests, writes.len());
        }
        let mut s = Session::open(opened(&c, "8:0")).unwrap();
        let (before, first) = (sim.count(READ), sim.drive(0, |d| d.reads.len()));
        run(&mut s, "validate".into()).unwrap();
        let (requests, read) = (sim.count(READ) - before, sim.drive(0, |d| d.reads.len()) - first);
        assert!(read >= 100 && (requests < 30) == together && (together || requests == read), "{requests} {read}");
    }
}

/// Every command on each drive, on the disk its own DOS formats.
#[test]
fn ieee_488_drives() {
    for kind in IEEE_488 {
        let (model, size, extension, two) = kind;
        let (c, sim, disks) = ieee_488("drives", kind);
        let (name, last) = if two { ("8:1", 1) } else { ("8", 0) };
        let d = opened(&c, name);
        assert!(d.media().unwrap().unreadable.is_some(), "{model}");
        assert!(format(&d, None, Options { id: Some("X9"), ..named("New Disk") }, false, true).unwrap(), "{model}");
        assert_eq!(std::fs::metadata(&disks[last]).unwrap().len(), size, "{model}");

        // The disk is the one the client itself makes for that drive.
        let own = file(&format!("cbm-drives-own.{extension}"), b"");
        std::fs::remove_file(&own).unwrap();
        let l = layout_of(&d).unwrap();
        assert!(create_image(&own, &l, Options { id: Some("X9"), ..named("New Disk") }, true).unwrap());
        let (got, own) = (std::fs::read(&disks[last]).unwrap(), std::fs::read(&own).unwrap());
        for (n, (a, b)) in got.chunks(256).zip(own.chunks(256)).enumerate() {
            // The simulator fills the other sectors with 1.
            assert!(a == b || a.iter().all(|&x| x == 1), "{model} sector {n}");
        }

        let mut s = Session::open(d.clone()).unwrap();
        let game = file("cbm-drives-game", &bytes(40_000, 5));
        let at = |rest: &str| format!("{name}:{rest}");
        for line in [
            format!("put {} {}", game.display(), at("GAME")),
            format!("cp {} {}", at("GAME"), at("TWO")),
            format!("mv {} {}", at("TWO"), at("THREE")),
            format!("rm {}", at("GAME")),
            format!("ls {}", at("")),
            "validate".into(),
            "info --free".into(),
        ] {
            run_file(&mut s, &line).unwrap_or_else(|e| panic!("{model}: {line}: {e}"));
        }
        let back = file("cbm-drives-back", b"");
        run_file(&mut s, &format!("get --yes {} {}", at("THREE"), back.display())).unwrap();
        assert!(std::fs::read(&back).unwrap() == bytes(40_000, 5), "{model}");

        let out = file(&format!("cbm-drives-out.{extension}"), b"");
        assert!(read_disk(&d, &out, true).unwrap(), "{model}");
        assert!(std::fs::read(&out).unwrap() == std::fs::read(&disks[last]).unwrap(), "{model}");
        assert!(format(&d, None, named("Quick"), true, true).unwrap(), "{model}");
        assert_eq!(volume::name(&d).as_deref(), Some("QUICK"), "{model}");
        assert!(write_disk(&d, &out, true, true).unwrap(), "{model}");
        assert_eq!(volume::name(&d).as_deref(), Some("NEW DISK"), "{model}");

        // Nothing went to the unit's other drive, and the drive has the map that is on
        // its disk once the session ends.
        assert!(!two || !used(&sim, 0, 0), "{model}");
        assert!(sim.drive(0, |d| d.drive(last as u8).unwrap().stale), "{model}");
        c.bye(crate::pipe::Reason::Finished, "");
        sim.drive(0, |d| {
            let d = d.drive(last as u8).unwrap();
            assert!(!d.stale, "{model}");
            assert_eq!(d.commands.last().unwrap(), &format!("I{last}"), "{model}");
        });
    }
}

/// A hard disk's first track has the drive's own data, so nothing writes there.
#[test]
fn a_hard_disks_first_track_is_left() {
    let kind = IEEE_488[5];
    let (c, sim, disks) = ieee_488("track0", kind);
    let d = opened(&c, "8");
    assert!(format(&d, None, named("Old"), false, true).unwrap());
    let mut old = std::fs::read(&disks[0]).unwrap();
    let track = 128 * 256;
    // After the places of the others and the list of bad blocks.
    old[512..track].copy_from_slice(&bytes(track - 512, 6));
    std::fs::write(&disks[0], &old).unwrap();
    let mut new = old.clone();
    new[512..track].copy_from_slice(&bytes(track - 512, 7));
    new[2 * track..3 * track].copy_from_slice(&bytes(track, 8));
    let image = file("cbm-track0-new.d90", &new);
    assert!(write_disk(&d, &image, true, true).unwrap());
    let got = std::fs::read(&disks[0]).unwrap();
    assert!(got[..track] == old[..track] && got[track..] == new[track..]);
    assert!(test_floppy(&d, 1, named("Tested"), true).unwrap());
    assert!(sim.drive(0, |d| d.writes.iter().all(|w| w.0 > 0)));
    // It is read, for the image to be the entire disk.
    let out = file("cbm-track0-out.d90", b"");
    assert!(read_disk(&d, &out, true).unwrap());
    assert_eq!(std::fs::metadata(&out).unwrap().len(), kind.1);
}

#[test]
fn copies_between_ieee_488_drives() {
    for kind in IEEE_488.into_iter().filter(|k| k.3) {
        let (model, ..) = kind;
        let (c, _, disks) = ieee_488("copies", kind);
        for name in ["8:0", "8:1"] {
            assert!(format(&opened(&c, name), None, named(if name == "8:0" { "First" } else { "Second" }), false, true).unwrap());
        }
        let (a, b) = c.pair("8:0", "8:1", None).unwrap();
        assert!(copy(&disk(a), Some(&disk(b.unwrap())), true, no_swap).unwrap(), "{model}");
        assert!(std::fs::read(&disks[0]).unwrap() == std::fs::read(&disks[1]).unwrap(), "{model}");
    }
    // A drive that can't have the disk.
    let small = file("cbm-copies-small.d64", &d64(320, "SMALL", b"SM"));
    for (model, _, extension, _) in IEEE_488 {
        let (c, _, _) = ieee_488("source", IEEE_488.into_iter().find(|k| k.0 == model).unwrap());
        drop(c);
        let path = file(&format!("cbm-copies-large.{extension}"), &[0; 256]);
        let (c, _) = start(vec![Cbm { model, unformatted: true, ..drive(&path) }, drive(&small)], 65024, |_| vec![]);
        c.session().unwrap();
        assert!(format(&opened(&c, "8"), None, named("Large"), false, true).unwrap());
        let (a, b) = c.pair("8", "9", None).unwrap();
        let r = copy(&disk(a), Some(&disk(b.unwrap())), true, no_swap);
        let number = model.rsplit(' ').next().unwrap();
        match extension {
            "d64" => assert!(r.unwrap(), "{model}"),
            _ => assert_eq!(r.unwrap_err(), format!("9: {number} drive required")),
        }
    }
}

/// A 2040's format writes no data, so `read-disk` and the copies tell a sector that has
/// never been written from one whose data is lost by the disk's map.
#[test]
fn a_2040s_disk_has_sectors_without_data() {
    let (c, sim, disks) = ieee_488("no-data", IEEE_488[0]);
    let l = commodore::d2040();
    let out = file("cbm-no-data-out.d67", b"");
    let set = |f: &dyn Fn(&mut Cbm)| sim.drive(0, |d| f(d.drive(1).unwrap()));
    let place = |t: &Track, s: u32| (t.number as u8, s as u8);
    // The disk's image, with zeros for the sectors that have no data.
    let image = || {
        let mut image = std::fs::read(&disks[1]).unwrap();
        let no_data = sim.drive(0, |d| d.drive(1).unwrap().no_data.clone());
        for t in l.tracks() {
            for s in (0..t.sectors).filter(|&s| no_data.contains(&place(t, s))) {
                image[t.offset as usize + s as usize * 256..][..256].fill(0);
            }
        }
        (image, no_data)
    };
    let d = opened(&c, "8:1");
    let bad = |d: &Arc<Disk>| -> Vec<(u8, u8)> {
        let free = may_be_unwritten(d, &l);
        l.tracks().iter().flat_map(|t| read_track_without(d, t, &[], &free).unwrap().1.into_iter().map(|u| place(t, u.sector))).collect()
    };
    let reads = |want: bool| {
        assert_eq!(read_disk(&d, &out, true).unwrap(), want);
        assert!(std::fs::read(&out).unwrap() == image().0);
    };

    // Just formatted. Each sector without data is tried twice.
    assert!(format(&d, None, named("Half"), false, true).unwrap());
    assert_eq!(image().1.len(), 670);
    let before = sim.count(READ);
    reads(true);
    let requests = sim.count(READ) - before;
    assert!((2 * 670..=2 * 670 + 35 + 25).contains(&requests), "{requests}");

    // Half full. A deleted file's sectors are free and have data.
    let mut s = Session::open(d.clone()).unwrap();
    let game = file("cbm-no-data-game", &bytes(40_000, 5));
    for line in [format!("put {} 8:1:ONE", game.display()), format!("put {} 8:1:TWO", game.display()), "rm --yes 8:1:ONE".into()] {
        run_file(&mut s, &line).unwrap();
    }
    drop(s);
    let d = opened(&c, "8:1");
    let free = may_be_unwritten(&d, &l);
    assert!(image().1.iter().all(|p| free.contains(&(p.0 as u16, p.1 as u16))) && free.len() > image().1.len());
    reads(true);
    let to = opened(&c, "8:0");
    let no_wait = || -> Result<(), String> { panic!("no swap with two drives") };
    let formatted = |d: &Arc<Disk>| format(d, None, named("Copy"), false, true).unwrap();
    assert!(formatted(&to));
    assert!(copy(&d, Some(&to), true, no_wait).unwrap());
    assert!(std::fs::read(&disks[0]).unwrap() == image().0);
    assert!(sim.count(COPY_TRACK) < 35);

    // Written over a disk without data, and compared with it.
    assert!(formatted(&to));
    assert!(write_disk(&to, &out, true, true).unwrap());
    assert!(std::fs::read(&disks[0]).unwrap() == image().0);

    // One that is in use, in the file TWO.
    let used = l.tracks().iter().flat_map(|t| (0..t.sectors).map(move |s| place(t, s)));
    let used = used.filter(|p| p.0 != 18 && !free.contains(&(p.0 as u16, p.1 as u16))).nth(3).unwrap();
    set(&|d| d.weak = [(used, 9)].into());
    assert_eq!(bad(&d), []);
    reads(true);
    set(&|d| _ = d.no_data.insert(used));
    for ignores_tries in [true, false] {
        set(&|d| d.ignores_tries = ignores_tries);
        assert_eq!(bad(&d), [used]);
        reads(false);
    }
    assert!(!copy(&d, Some(&to), true, no_wait).unwrap());
    assert!(std::fs::read(&disks[0]).unwrap() == image().0);
    set(&|d| _ = d.no_data.remove(&used));
    // Any other error of a free one is a bad sector.
    let other = *free.iter().find(|p| !image().1.contains(&(p.0 as u8, p.1 as u8))).unwrap();
    let other = (other.0 as u8, other.1 as u8);
    set(&|d| d.bad_read = [other].into());
    assert_eq!(bad(&d), [other]);
    // A weak one that has data is kept if either try finds it.
    set(&|d| (d.bad_read, d.weak) = ([].into(), [(other, 1)].into()));
    reads(true);
    assert!(sim.drive(0, |d| d.drive(1).unwrap().weak[&other]) == 0);

    // A damaged map: a count that isn't its bits', then a file's first sector free.
    let good = std::fs::read(&disks[1]).unwrap();
    let start = &good[HEADER + 256..][3..5];
    let entry = HEADER + 4 + (used.0 as usize - 1) * 4;
    let mut start_free = good.clone();
    let start_entry = HEADER + 4 + (start[0].max(1) as usize - 1) * 4;
    start_free[start_entry] += 1;
    start_free[start_entry + 1 + start[1] as usize / 8] |= 1 << (start[1] % 8);
    let mut count = good.clone();
    count[entry] ^= 1;
    for damaged in [count, start_free] {
        std::fs::write(&disks[1], &damaged).unwrap();
        let d = opened(&c, "8:1");
        assert_eq!(may_be_unwritten(&d, &l).len(), 0);
        assert_eq!(bad(&d).len(), image().1.len());
    }
    std::fs::write(&disks[1], &good).unwrap();
    // One that can't be read.
    set(&|d| d.bad_read = [(18, 0)].into());
    assert_eq!(bad(&opened(&c, "8:1")).len(), image().1.len() + 1);
    set(&|d| d.bad_read = [].into());

    // A copy in one drive.
    let (d, want) = (opened(&c, "8:1"), image().0);
    assert!(formatted(&to));
    let swap = || -> Result<(), String> {
        set(&|d| d.insert(Some(open(&disks[0]))));
        Ok(())
    };
    assert!(copy(&d, None, true, swap).unwrap());
    assert!(std::fs::read(&disks[0]).unwrap() == want);
}

/// A test formats the disk once. The empty disk at the end is the drive's own.
#[test]
fn a_2040_formats_once_in_a_test() {
    let (c, sim, disks) = ieee_488("test-once", IEEE_488[0]);
    let options = || Options { id: Some("T1"), ..named("Tested") };
    let d = opened(&c, "8:1");
    assert!(test_floppy(&d, 1, options(), true).unwrap());
    let formats = sim.drive(0, |d| d.drive(1).unwrap().commands.iter().filter(|c| c.starts_with('N')).count());
    assert_eq!(formats, 1);
    assert_eq!(volume::name(&d).as_deref(), Some("TESTED"));
    assert!(format(&opened(&c, "8:0"), None, options(), false, true).unwrap());
    let (tested, own) = (std::fs::read(&disks[1]).unwrap(), std::fs::read(&disks[0]).unwrap());
    let track = HEADER..HEADER + 20 * 256;
    assert!(tested[track.clone()] == own[track]);
    c.bye(crate::pipe::Reason::Finished, "");
    assert_eq!(sim.drive(0, |d| d.drive(1).unwrap().commands.last().cloned()).as_deref(), Some("I1"));
}

/// A 4040 reads a 2040's disk, but for sector 19 of tracks 18 to 24, and can't write it.
#[test]
fn a_2040s_disk_in_a_4040() {
    let (c, sim, disks) = ieee_488("2040-in-4040", IEEE_488[0]);
    let options = || Options { id: Some("AB"), ..named("Old") };
    assert!(format(&opened(&c, "8:0"), None, options(), false, true).unwrap());
    let mut s = Session::open(opened(&c, "8:0")).unwrap();
    let game = file("cbm-2040-in-4040-game", &bytes(40_000, 5));
    run_file(&mut s, &format!("put {} 8:0:GAME", game.display())).unwrap();
    let large = file("cbm-2040-in-4040-large", &bytes(100_000, 6));
    run_file(&mut s, &format!("put {} 8:0:LARGE", large.display())).unwrap();
    drop(s);
    c.bye(crate::pipe::Reason::Finished, "");
    let old = std::fs::read(&disks[0]).unwrap();
    std::fs::write(&disks[1], &old).unwrap();
    let no_data = sim.drive(0, |d| d.no_data.clone());
    for n in [0, 1] {
        sim.drive(0, |d| {
            let d = d.drive(n).unwrap();
            (d.model, d.ignores_tries, d.unformatted, d.known) = (cbm::D4040, true, false, false);
            d.no_data = no_data.clone();
        });
    }
    c.session().unwrap();

    let d = opened(&c, "8:0");
    let l = layout_of(&d).unwrap();
    assert_eq!((l.kind, l.sectors()), (commodore::D2040, 690));
    let seven: Vec<(u16, u32)> = (18..=24).map(|t| (t, 19)).collect();
    let free = may_be_unwritten(&d, &l);
    let bad = l.tracks().iter().flat_map(|t| read_track_without(&d, t, &[], &free).unwrap().1.into_iter().map(|u| (t.number, u.sector)));
    assert_eq!(bad.collect::<Vec<_>>(), seven);
    let out = file("cbm-2040-in-4040.d67", b"");
    assert!(!read_disk(&d, &out, true).unwrap());
    let mut want = old.clone();
    for (t, s) in seven {
        want[l.track(t).unwrap().offset as usize + s as usize * 256..][..256].fill(0);
    }
    assert!(std::fs::read(&out).unwrap() == want);
    let wrong = file("cbm-2040-in-4040.d64", b"");
    assert_eq!(read_disk(&d, &wrong, true).unwrap_err(), format!("{}: .d67 file required for drive 8:0", wrong.display()));

    // It isn't copied, to either drive, and files aren't written to it.
    let no_swap = || -> Result<(), String> { panic!("nothing is read") };
    assert_eq!(copy(&d, Some(&opened(&c, "8:1")), true, no_swap).unwrap_err(), "8:1: 2040 drive required");
    assert_eq!(copy(&d, None, true, no_swap).unwrap_err(), "8:0: 2040 drive required");
    let mut s = Session::open(d.clone()).unwrap();
    let back = file("cbm-2040-in-4040-back", b"");
    run_file(&mut s, &format!("get --yes 8:0:GAME {}", back.display())).unwrap();
    assert!(std::fs::read(&back).unwrap() == bytes(40_000, 5));
    let e = run_file(&mut s, &format!("put {} 8:0:TWO", game.display())).unwrap_err();
    assert_eq!(e, "8:0: write-protected. The disk's DOS version is $01, and writing requires version A");
    let e = run_file(&mut s, &format!("get --yes 8:0:LARGE {}", back.display())).unwrap_err();
    assert!(e.contains(": 66,ILLEGAL TRACK OR SECTOR,"), "{e}");
    assert!(std::fs::read(&disks[0]).unwrap() == old);

    // An image of the 4040's own disk formats it first, and so does a format.
    let image = file("cbm-2040-in-4040-new.d64", &d64(410, "NEW", b"NW"));
    assert!(write_disk(&opened(&c, "8:0"), &image, true, true).unwrap());
    assert!(std::fs::read(&disks[0]).unwrap() == d64(410, "NEW", b"NW"));
    assert!(format(&opened(&c, "8:1"), None, named("New"), false, true).unwrap());
    assert_eq!(layout_of(&opened(&c, "8:1")).unwrap().kind, commodore::D1541);
}

/// `format --quick` in a 2040 leaves the disk that the drive's own quick format does,
/// without it.
#[test]
fn a_quick_format_in_a_2040() {
    let (c, sim, disks) = ieee_488("quick-2040", IEEE_488[0]);
    let quick = |d: &Arc<Disk>| format(d, None, named("Quick"), true, true);
    let formats = |n: u8| sim.drive(0, |d| d.drive(n).unwrap().commands.iter().filter(|c| c.starts_with('N')).count());
    for name in ["8:0", "8:1"] {
        let d = opened(&c, name);
        assert_eq!(quick(&d).unwrap_err(), format!("{name}: 21,READ ERROR,18,00\nFormat failed. Drive {name} may be partially erased."));
        assert_eq!((formats(0), formats(1)), if name == "8:0" { (0, 0) } else { (1, 0) });
        assert!(format(&d, None, Options { id: Some("AB"), ..named("Old") }, false, true).unwrap());
    }
    let mut s = Session::open(opened(&c, "8:1")).unwrap();
    let game = file("cbm-quick-2040-game", &bytes(3_000, 5));
    for n in 0..12 {
        run_file(&mut s, &format!("put {} 8:1:GAME{n}", game.display())).unwrap();
    }
    drop(s);
    // The disk has the ID of another disk that was copied to it.
    let mut old = std::fs::read(&disks[1]).unwrap();
    old[HEADER + 0xA2..HEADER + 0xA4].copy_from_slice(b"XX");
    let own = sim.drive(0, |d| {
        std::fs::write(&disks[1], &old).unwrap();
        assert_eq!(d.command(b"N1:QUICK"), b"00, OK,00,00\r");
        std::fs::read(&disks[1]).unwrap()
    });
    std::fs::write(&disks[1], &old).unwrap();
    let before = formats(1);
    assert!(quick(&opened(&c, "8:1")).unwrap());
    assert_eq!(formats(1), before);
    let got = std::fs::read(&disks[1]).unwrap();
    assert!(got == own && got != old);
    assert_eq!(&got[HEADER + 0xA2..HEADER + 0xA4], b"AB");
}

/// The format of these drives doesn't return error 26 for a protected disk.
#[test]
fn ieee_488_disks_that_are_protected() {
    for kind in IEEE_488.into_iter().filter(|k| !matches!(k.0, cbm::D9060 | cbm::D9090)) {
        let (model, last) = (kind.0, kind.3 as u8);
        let (c, sim, disks) = ieee_488("protected", kind);
        let name = if kind.3 { "8:1" } else { "8" };
        let set = |f: &dyn Fn(&mut Cbm)| sim.drive(0, |d| f(d.drive(last).unwrap()));
        let formats = || sim.drive(0, |d| d.drive(last).unwrap().commands.iter().filter(|c| c.starts_with('N')).count());
        let d = opened(&c, name);
        assert!(format(&d, None, Options { id: Some("AA"), ..named("Old") }, false, true).unwrap(), "{model}");
        let old = std::fs::read(&disks[last as usize]).unwrap();

        set(&|d| d.write_protected = true);
        let want = format!("{name}: write-protected");
        assert_eq!(format(&d, None, named("New"), false, true).unwrap_err(), want, "{model}");
        assert_eq!(format(&d, None, named("New"), true, true).unwrap_err(), want, "{model}");
        assert_eq!(test_floppy(&d, 1, Options::default(), true).unwrap_err(), want, "{model}");
        let image = file(&format!("cbm-protected-image.{}", kind.2), b"");
        std::fs::write(&image, vec![7; kind.1 as usize]).unwrap();
        assert_eq!(write_disk(&d, &image, true, false).unwrap_err(), want, "{model}");
        if kind.3 {
            let from = opened(&c, "8:0");
            assert!(format(&from, None, named("From"), false, true).unwrap(), "{model}");
            let no_swap = || -> Result<(), String> { panic!("no swap with two drives") };
            assert_eq!(copy(&from, Some(&d), true, no_swap).unwrap_err(), want, "{model}");
        }
        assert_eq!(formats(), 1, "{model}");
        assert!(std::fs::read(&disks[last as usize]).unwrap() == old, "{model}");

        // The header is written back as it was.
        let header = sim.drive(0, |d| *d.drive(last).unwrap().reads.last().unwrap());
        let writes = || sim.drive(0, |d| d.drive(last).unwrap().writes.clone());
        set(&|d| (d.write_protected, d.bad_format) = (false, true));
        let e = format(&d, None, named("New"), false, true).unwrap_err();
        assert!(e.contains(": 21,READ ERROR,00,00") && e.contains("\nFormat failed."), "{model}: {e}");
        assert_eq!((writes(), formats()), (vec![header], 2), "{model}");
        assert!(std::fs::read(&disks[last as usize]).unwrap() == old, "{model}");

        // Any other error is left for the format, and nothing is written after a failed read.
        set(&|d| (d.bad_format, d.bad_write) = (false, [header].into()));
        assert!(format(&d, None, named("Two"), false, true).unwrap(), "{model}");
        set(&|d| (d.bad_write, d.bad_read, d.writes) = ([].into(), [header].into(), vec![]));
        let _ = format(&d, None, named("Three"), false, true);
        assert_eq!((writes(), formats()), (vec![], 4), "{model}");
        set(&|d| d.bad_read = [].into());
        assert!(format(&d, None, named("Four"), false, true).unwrap(), "{model}");
        assert_eq!(volume::name(&d).as_deref(), Some("FOUR"), "{model}");

        // A drive that stops answering is waited for once.
        sim.drive(0, |d| d.hangs_after = Some(0));
        let e = check_protected(&d).unwrap_err();
        assert_eq!(sim.drive(0, |d| d.waits), 1, "{model}: {e}");
    }
}

/// The client finds a changed disk from its header, and an error of DOS 2.7 ends with
/// the drive's number.
#[test]
fn ieee_488_disks_that_change_or_fail() {
    for kind in IEEE_488.into_iter().filter(|k| k.3) {
        let model = kind.0;
        let (c, sim, disks) = ieee_488("change", kind);
        for name in ["8:0", "8:1"] {
            let options = Options { id: Some(if name == "8:0" { "AA" } else { "BB" }), ..named(name.split_once(':').unwrap().1) };
            assert!(format(&opened(&c, name), None, options, false, true).unwrap(), "{model}");
        }
        let mut s = Session::open_shell(opened(&c, "8:1")).unwrap();
        s.refresh().unwrap();
        assert_eq!(s.first_volume_name().as_deref(), Some("1"), "{model}");
        sim.drive(0, |d| d.drive(1).unwrap().insert(Some(open(&disks[0]))));
        s.refresh().unwrap();
        assert_eq!(s.first_volume_name().as_deref(), Some("0"), "{model}");
        let track = layout_of(&opened(&c, "8:1")).unwrap().track(10).unwrap().first as usize;
        let mut disk = std::fs::read(&disks[0]).unwrap();
        disk[(track + 3) * 256..][..256].fill(7);
        std::fs::write(&disks[0], disk).unwrap();
        sim.drive(0, |d| d.drive(1).unwrap().bad_read = [(10, 3)].into());
        let out = file(&format!("cbm-change-out.{}", kind.2), b"");
        assert!(!read_disk(&opened(&c, "8:1"), &out, true).unwrap(), "{model}");
        let (image, disk) = (std::fs::read(&out).unwrap(), std::fs::read(&disks[0]).unwrap());
        let differ: Vec<usize> = (0..).zip(image.chunks(256).zip(disk.chunks(256))).filter(|(_, (a, b))| a != b).map(|(n, _)| n).collect();
        assert_eq!(differ, [track + 3], "{model}");
        sim.drive(0, |d| d.drive(1).unwrap().insert(None));
        assert!(Session::open(opened(&c, "8:1")).is_err(), "{model}");
    }
}

/// Sectors on a track of a D9060, whose image these tests use.
const D9060_TRACK: usize = 128;

/// The offset of a sector in the image.
fn d9060(track: usize, sector: usize) -> usize {
    (track * D9060_TRACK + sector) * 256
}

/// Whether the image's map has a sector free, read without the code under test. The
/// count of its head's free sectors has to be right.
fn is_free(image: &[u8], track: usize, sector: usize) -> bool {
    let mut at = d9060(image[8] as usize, image[9] as usize);
    while !(image[at + 4]..image[at + 5]).contains(&(track as u8)) {
        at = d9060(image[at] as usize, image[at + 1] as usize);
    }
    let head = (track - image[at + 4] as usize) * 4 + sector / 32;
    let map = &image[at + 16 + head * 5..][..5];
    let bits = u32::from_le_bytes(map[1..].try_into().unwrap());
    assert_eq!(map[0] as u32, bits.count_ones(), "{track} {sector}");
    bits & 1 << (sector % 32) != 0
}

/// A D9060's image with a file that is on every head of tracks 77 and 78.
fn d9060_image(name: &str, volume: &str) -> PathBuf {
    let path = file(name, b"");
    std::fs::remove_file(&path).unwrap();
    let options = Options { name: Some(volume), id: Some("ID"), ..Options::default() };
    assert!(create_image(&path, &commodore::d9060(), options, true).unwrap());
    let game = file(&format!("{name}-game"), &bytes(60_000, 9));
    let mut s = Session::open(Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())))).unwrap();
    run_file(&mut s, &format!("put {} 8:GAME", game.display())).unwrap();
    path
}

/// Puts a drive's list of bad blocks in an image, as DOS 3.0 reads it.
fn set_bad_blocks(path: &PathBuf, bad: &[(usize, usize)]) {
    let mut b = std::fs::read(path).unwrap();
    let mut list = vec![0xFF; 2];
    for (track, sector) in bad {
        list.extend([0xFF, *track as u8, *sector as u8]);
    }
    list.extend([0xFF; 2]);
    let at = d9060(0, 1);
    b[at..at + 256].fill(0xFF);
    b[at..at + list.len()].copy_from_slice(&list);
    std::fs::write(path, b).unwrap();
}

/// D9060s as drives 8 and up, whose bad blocks fail.
fn d9060s(disks: &[(&PathBuf, &[(usize, usize)])]) -> (Connection, Sim) {
    let drives = disks.iter().map(|(path, bad)| {
        let bad: BTreeSet<cbm::Place> = bad.iter().map(|&(t, s)| (t as u8, s as u8)).collect();
        Cbm { model: cbm::D9060, bad_read: bad.clone(), bad_write: bad, ..drive(path) }
    });
    let (c, sim) = start(drives.collect(), 65024, |_| vec![]);
    c.session().unwrap();
    (c, sim)
}

/// Places that are free and used in the image, and that are in the directory's track.
const FREE: (usize, usize) = (20, 5);
const USED: (usize, usize) = (77, 40);
const FREE_IN_DIRECTORY_TRACK: (usize, usize) = (76, 100);
const DIRECTORY: (usize, usize) = (76, 10);

/// The copy in `after` of the image `new`, on a disk that had `before` and has the bad
/// blocks `bad`.
fn check_copy(after: &[u8], new: &[u8], before: &[u8], bad: &[(usize, usize)]) {
    assert!(after[..d9060(1, 0)] == before[..d9060(1, 0)], "the drive's own data");
    let mut maps = Vec::new();
    let mut at = (new[8] as usize, new[9] as usize);
    while at.0 != 0xFF {
        maps.push(at);
        at = (new[d9060(at.0, at.1)] as usize, new[d9060(at.0, at.1) + 1] as usize);
    }
    for track in 1..153 {
        for sector in 0..D9060_TRACK {
            let place = (track, sector);
            let [a, n] = [after, new].map(|b| &b[d9060(track, sector)..][..256]);
            if !maps.contains(&place) && !bad.contains(&place) {
                assert!(a == n, "{place:?}");
            }
            let want = is_free(new, track, sector) && !bad.contains(&place);
            assert_eq!(is_free(after, track, sector), want, "{place:?}");
        }
    }
}

#[test]
fn a_hard_disks_bad_blocks_are_left_out_of_a_copy() {
    let source = d9060_image("cbm-bad-source.d90", "Source");
    let new = std::fs::read(&source).unwrap();
    assert!(is_free(&new, FREE.0, FREE.1) && is_free(&new, 76, 100) && !is_free(&new, USED.0, USED.1));
    for (name, bad, written) in [
        ("free", &[FREE, FREE_IN_DIRECTORY_TRACK][..], true),
        ("used", &[FREE, USED], false),
        ("directory", &[DIRECTORY], false),
        ("none", &[], true),
    ] {
        for copied in [false, true] {
            let target = d9060_image(&format!("cbm-bad-{name}.d90"), "Target");
            set_bad_blocks(&target, bad);
            let before = std::fs::read(&target).unwrap();
            let (c, sim) = d9060s(&[(&source, &[]), (&target, bad)]);
            let result = if copied {
                let (a, b) = c.pair("8", "9", None).unwrap();
                copy(&disk(a), Some(&disk(b.unwrap())), true, no_swap).unwrap()
            } else {
                let d = opened(&c, "9");
                let (data, skipped) = hard_disk::fit(&d, &commodore::d9060(), new.clone()).unwrap();
                let r = write_disk(&d, &source, true, false).unwrap();
                // Verifying allows for the bad blocks' bits in the map, and nothing else.
                let l = commodore::d9060();
                // A bad block that the image has data in fails.
                assert_eq!(verify_disk(&d, &l, &data, &skipped).unwrap(), written, "{name}");
                let mut other = data.clone();
                other[d9060(1, 0) + 17] ^= 2;
                assert!(!verify_disk(&d, &l, &other, &skipped).unwrap(), "{name}");
                r
            };
            assert_eq!(result, written, "{name} {copied}");
            check_copy(&std::fs::read(&target).unwrap(), &new, &before, bad);
            let tried = |d: &mut Cbm| bad.iter().any(|&(t, s)| d.writes.contains(&(t as u8, s as u8)));
            assert!(!sim.drive(1, tried), "{name}: a bad block isn't written");
        }
    }
}

/// Reading a disk leaves out the bad blocks in the drive's list that nothing uses. DOS
/// has them all marked used in the map.
#[test]
fn a_hard_disks_unused_bad_blocks_are_not_read() {
    // A file's block that isn't its first, and its first.
    let source = d9060_image("cbm-read-bad.d90", "Source");
    let image = std::fs::read(&source).unwrap();
    let entry = d9060(DIRECTORY.0, DIRECTORY.1);
    let first = (image[entry + 3] as usize, image[entry + 4] as usize);
    let second = (image[d9060(first.0, first.1)] as usize, image[d9060(first.0, first.1) + 1] as usize);
    assert!(first.0 != 0 && second.0 != 0);
    let out = file("cbm-read-bad-out.d90", &[]);
    for (name, listed, fails, reported) in [
        ("unused", &[FREE, FREE_IN_DIRECTORY_TRACK][..], &[FREE, FREE_IN_DIRECTORY_TRACK][..], &[][..]),
        ("in a file", &[FREE, second], &[FREE, second], &[second]),
        ("at its start", &[first, FREE], &[first, FREE], &[first]),
        ("directory", &[DIRECTORY, FREE], &[DIRECTORY, FREE], &[DIRECTORY]),
        ("two of a file's, that can be read", &[first, second], &[], &[]),
        ("not in the list", &[FREE], &[FREE_IN_DIRECTORY_TRACK], &[FREE_IN_DIRECTORY_TRACK]),
    ] {
        std::fs::write(&source, &image).unwrap();
        set_bad_blocks(&source, listed);
        let l = commodore::d9060();
        let on_disk = Arc::new(Disk::new(Box::new(FileBackend::open(&source).unwrap())));
        hard_disk::finish(&on_disk, &on_disk, &l, &hard_disk::listed(&on_disk, &l).unwrap()).unwrap();
        let mut want = std::fs::read(&source).unwrap();
        assert!(listed.iter().all(|&(t, s)| !is_free(&want, t, s)), "{name}");
        for &(t, s) in fails {
            want[d9060(t, s)..][..256].fill(0);
        }
        let (c, sim) = d9060s(&[(&source, fails)]);
        assert_eq!(read_disk(&opened(&c, "8"), &out, true).unwrap(), reported.is_empty(), "{name}");
        assert!(std::fs::read(&out).unwrap() == want, "{name}");
        for p in listed.iter().filter(|p| !reported.contains(p) && fails.contains(p)) {
            assert!(!sim.drive(0, |d: &mut Cbm| d.reads.contains(&(p.0 as u8, p.1 as u8))), "{name}: {p:?}");
        }
    }
}

/// A copy leaves out the source's bad blocks that nothing uses, and reports them all when
/// one is used.
#[test]
fn the_sources_unused_bad_blocks_are_not_copied() {
    let source = d9060_image("cbm-copy-bad.d90", "Source");
    let image = std::fs::read(&source).unwrap();
    let l = commodore::d9060();
    for (name, listed, unused) in [
        ("unused", &[FREE, FREE_IN_DIRECTORY_TRACK][..], true),
        ("in a file", &[FREE, USED], false),
        ("directory", &[DIRECTORY], false),
        ("none", &[], true),
    ] {
        std::fs::write(&source, &image).unwrap();
        set_bad_blocks(&source, listed);
        let on_disk = Arc::new(Disk::new(Box::new(FileBackend::open(&source).unwrap())));
        hard_disk::finish(&on_disk, &on_disk, &l, &hard_disk::listed(&on_disk, &l).unwrap()).unwrap();
        assert_eq!(l.tracks().iter().map(|t| hard_disk::unused(&on_disk, &l).on(t).len()).sum::<usize>(), if unused { listed.len() } else { 0 }, "{name}");
        if name == "directory" {
            // DOS doesn't put the directory in a bad block, so there is nothing to copy.
            continue;
        }
        let target = d9060_image("cbm-copy-bad-to.d90", "Target");
        let (c, sim) = d9060s(&[(&source, listed), (&target, &[])]);
        let (a, b) = c.pair("8", "9", None).unwrap();
        assert_eq!(copy(&disk(a), Some(&disk(b.unwrap())), true, no_swap).unwrap(), unused, "{name}");
        let (from, to) = (std::fs::read(&source).unwrap(), std::fs::read(&target).unwrap());
        for at in (d9060(1, 0)..from.len()).step_by(256) {
            let failed = listed.iter().any(|&(t, s)| d9060(t, s) == at);
            let want = if failed { &[0; 256][..] } else { &from[at..at + 256] };
            assert!(to[at..at + 256] == *want, "{name}: {at:#x}");
        }
        let read = |d: &mut Cbm| listed.iter().any(|&(t, s)| d.reads.contains(&(t as u8, s as u8)));
        assert_eq!(sim.drive(0, read), !unused, "{name}");
    }
}

/// A test passes with the bad blocks that were in the drive's list, and fails with
/// another. The format before the test adds that one to the list.
#[test]
fn a_test_allows_for_the_drives_own_bad_blocks() {
    for (listed, bad, passes) in [(&[FREE][..], &[FREE][..], true), (&[FREE], &[FREE, USED], false), (&[], &[FREE], false), (&[], &[], true)] {
        let path = d9060_image("cbm-test-bad.d90", "Tested");
        set_bad_blocks(&path, listed);
        let (c, _sim) = d9060s(&[(&path, bad)]);
        assert_eq!(test_floppy(&opened(&c, "8"), 1, named("New"), true).unwrap(), passes, "{listed:?} {bad:?}");
    }
}

/// A format without an ID keeps the list of bad blocks, and one with an ID makes it again.
#[test]
fn a_full_format_makes_a_new_list_of_bad_blocks() {
    let path = d9060_image("cbm-format-bad.d90", "Old");
    set_bad_blocks(&path, &[USED]);
    let list = |path: &PathBuf| std::fs::read(path).unwrap()[d9060(0, 1)..][..8].to_vec();
    let (c, _sim) = d9060s(&[(&path, &[FREE])]);
    for (quick, want) in [(true, USED), (false, FREE)] {
        format(&opened(&c, "8"), None, named("New"), quick, true).unwrap();
        assert_eq!(list(&path)[2..5], [0xFF, want.0 as u8, want.1 as u8], "{quick}");
    }
}

/// The message for a bad block that the image has data in is the one for a sector that
/// can't be written.
#[test]
fn a_bad_block_with_data_is_reported() {
    let source = d9060_image("cbm-bad-report.d90", "Source");
    let image = Arc::new(Disk::new(Box::new(FileBackend::open(&source).unwrap())));
    let target = d9060_image("cbm-bad-report-to.d90", "Target");
    set_bad_blocks(&target, &[FREE, USED]);
    let to = Arc::new(Disk::new(Box::new(FileBackend::open(&target).unwrap())));
    let l = commodore::d9060();
    let skipped = hard_disk::skipped(&to, &image, &l).unwrap();
    let lost: Vec<(u16, Vec<u32>)> = l.tracks().iter().map(|t| (t.number, skipped.lost_on(t))).filter(|t| !t.1.is_empty()).collect();
    assert_eq!(lost, [(77, vec![40])]);
    // One that is the source's own bad block doesn't have data.
    set_bad_blocks(&source, &[USED]);
    let image = Arc::new(Disk::new(Box::new(FileBackend::open(&source).unwrap())));
    let skipped = hard_disk::skipped(&to, &image, &l).unwrap();
    assert!(l.tracks().iter().all(|t| skipped.lost_on(t).is_empty()));
}

/// DOS puts the header and directory after bad blocks, and has their places in the
/// disk's first sector.
#[test]
fn a_hard_disk_with_its_directory_in_another_place() {
    let source = d9060_image("cbm-moved.d90", "Moved");
    let mut b = std::fs::read(&source).unwrap();
    for (from, to) in [(20, 21), (10, 11)] {
        let sector = b[d9060(76, from)..][..256].to_vec();
        b[d9060(76, to)..][..256].copy_from_slice(&sector);
        b[d9060(76, from)..][..256].fill(0xE5);
    }
    b[d9060(76, 21) + 1] = 11;
    (b[5], b[7]) = (11, 21);
    std::fs::write(&source, &b).unwrap();
    set_bad_blocks(&source, &[(76, 10), (76, 20)]);
    let target = d9060_image("cbm-moved-to.d90", "Target");
    let (c, _) = d9060s(&[(&source, &[(76, 10), (76, 20)]), (&target, &[])]);
    let d = opened(&c, "8");
    assert_eq!(volume::name(&d).as_deref(), Some("MOVED"));
    let mut s = Session::open(d).unwrap();
    for line in ["type 8:GAME", "validate", "cp 8:GAME 8:TWO", "rm 8:GAME", "validate"] {
        run_file(&mut s, line).unwrap_or_else(|e| panic!("{line}: {e}"));
    }
    let b = std::fs::read(&source).unwrap();
    assert!(!is_free(&b, 76, 10) && !is_free(&b, 76, 20) && !is_free(&b, 76, 11) && !is_free(&b, 76, 21));
    // A copy to a disk that has them in the usual place.
    let (a, b) = c.pair("8", "9", None).unwrap();
    copy(&disk(a), Some(&disk(b.unwrap())), true, no_swap).unwrap();
    let mut s = Session::open(opened(&c, "9")).unwrap();
    assert_eq!(s.first_volume_name().as_deref(), Some("MOVED"));
    run_file(&mut s, "type 8:TWO").unwrap_err();
    run_file(&mut s, "type 9:TWO").unwrap();
}

/// `validate` doesn't free bad blocks, in a list that goes on in another block.
#[test]
fn validate_keeps_bad_blocks() {
    let path = d9060_image("cbm-bad-validate.d90", "Bad");
    let mut b = std::fs::read(&path).unwrap();
    // The first block of the list is full, and ends in the middle of a track's sectors.
    let list = d9060(0, 1);
    b[list..list + 256].fill(0);
    b[list..list + 4].copy_from_slice(&[0, 2, 0xFF, 30]);
    (0..252).for_each(|n| b[list + 4 + n] = (n % 100) as u8);
    let more = d9060(0, 2);
    b[more..more + 256].fill(0xFF);
    b[more + 2..more + 9].copy_from_slice(&[101, 102, 0xFF, 31, 7, 0xFF, 0xFF]);
    std::fs::write(&path, &b).unwrap();
    let mut s = Session::open(Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())))).unwrap();
    run_file(&mut s, "validate").unwrap();
    let b = std::fs::read(&path).unwrap();
    for sector in 0..D9060_TRACK {
        assert_eq!(is_free(&b, 30, sector), !(sector < 100 || sector == 101 || sector == 102), "{sector}");
        assert_eq!(is_free(&b, 31, sector), sector != 7, "{sector}");
    }
    // A list that loops is an error, and nothing is changed.
    let mut looped = b.clone();
    looped[more..more + 2].copy_from_slice(&[0, 1]);
    looped[more + 2..more + 256].fill(3);
    std::fs::write(&path, &looped).unwrap();
    let mut s = Session::open(Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())))).unwrap();
    assert_eq!(run_file(&mut s, "validate").unwrap_err(), "8: the list of bad sectors is damaged");
    assert!(std::fs::read(&path).unwrap() == looped);
}

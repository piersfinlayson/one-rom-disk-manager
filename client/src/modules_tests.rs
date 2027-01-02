//! Tests of the loader with `test/modules/test`, on a ROM that keeps the rules
//! of the Disk Manager ROM's module requests.

use super::*;

const C64: &[u8] = include_bytes!("../test/modules/test/c64.bin");
/// `test/modules/test/test.s` assembled for a C64 with PAGE $9C, ZERO_PAGE $54,
/// VARIABLES $9C9F, BASE_TABLE $12FB and DRIVE_TABLE $2400.
const C64_AT: &[u8] = include_bytes!("../test/modules/test/c64.at");

/// A copy of `file` with `change` made to it and FILE_CRC set again.
fn changed(file: &[u8], change: impl Fn(&mut Vec<u8>, usize)) -> Vec<u8> {
    let requires = file[4] as usize;
    let parts = file[5 + 3 * requires + 5] as usize;
    let image = 4 + 1 + 3 * requires + 7 + 3 * parts + 2;
    let mut b = file.to_vec();
    change(&mut b, image);
    b[image + 6..image + 10].fill(0);
    let crc = CRC.checksum(&b).to_le_bytes();
    b[image + 6..image + 10].copy_from_slice(&crc);
    b
}

fn numbered(number: u16, version: u8) -> Vec<u8> {
    changed(C64, |b, at| {
        b[at + 2..at + 4].copy_from_slice(&number.to_le_bytes());
        b[at + 4] = version;
    })
}

/// The test module without parts, which can run from its slot.
fn one_rom(number: u16) -> Vec<u8> {
    let f = File::parse(C64).unwrap();
    let mut b = b"MOD\x01".to_vec();
    b.push(f.requires.len() as u8);
    f.requires.iter().for_each(|r| b.extend_from_slice(&[r.0, r.1, r.2]));
    b.extend_from_slice(&[f.ram_pages, f.zero_page, 8, 0, 1, 0, 1]);
    b.extend_from_slice(&(f.code_len as u16).to_le_bytes());
    let image = b.len();
    b.extend_from_slice(&f.image[..256]);
    b.extend_from_slice(&[0, 0]);
    b[image + 2..image + 4].copy_from_slice(&number.to_le_bytes());
    b[image + 6..image + 10].fill(0);
    let crc = CRC.checksum(&b).to_le_bytes();
    b[image + 6..image + 10].copy_from_slice(&crc);
    b
}

const SLOT_PAGES: usize = 32;

struct Mock {
    areas: Vec<(u8, u16, u16)>,
    group_minor: u8,
    group_major: u8,
    slot: u8,
    slots: u8,
    max_data: usize,
    pages: std::collections::BTreeMap<(u8, usize), Vec<u8>>,
    /// Place, slot and header.
    loaded: Vec<(u8, u8, Vec<u8>)>,
    failed: u64,
    start_status: u8,
    /// Whether MODULE_WRITE damages the first byte after the header.
    damages: bool,
    /// The request at which the session ends.
    lost_at: Option<u8>,
    sent: Vec<u8>,
    started: usize,
}

impl Mock {
    fn c64() -> Mock {
        Mock::new(vec![(AREA_RAM, 0x7400, 0x2B00), (AREA_ZERO_PAGE, 0x54, 44)])
    }

    fn vic20() -> Mock {
        Mock::new(vec![
            (AREA_VARIABLES, 0x0393, 82),
            (AREA_VARIABLES, 0x002C, 36),
            (AREA_WINDOW, 0xF200, 0x0D00),
            (AREA_ZERO_PAGE, 0x58, 24),
        ])
    }

    fn new(areas: Vec<(u8, u16, u16)>) -> Mock {
        Mock {
            areas,
            group_major: 1,
            group_minor: 0,
            slot: 3,
            slots: 5,
            max_data: 5376,
            pages: Default::default(),
            loaded: Vec::new(),
            failed: 0,
            start_status: OK,
            damages: false,
            lost_at: None,
            sent: Vec::new(),
            started: 0,
        }
    }

    fn page(&self, slot: u8, n: usize) -> Vec<u8> {
        let (slot, page) = (slot + (n / SLOT_PAGES) as u8, n % SLOT_PAGES);
        self.pages.get(&(slot, page)).cloned().unwrap_or(vec![0xFF; 256])
    }

    fn info(&self) -> Vec<u8> {
        let mut p = vec![1, 2, 3, 4, self.slot, self.slots, SLOT_PAGES as u8, 8, 6, 6, self.areas.len() as u8, 6];
        for g in 1..=6u8 {
            p.extend_from_slice(&[g, self.group_major, self.group_minor, 0, 0x12, 0x10 * g]);
        }
        for &(kind, address, size) in &self.areas {
            p.extend_from_slice(&[kind, 0]);
            p.extend_from_slice(&address.to_be_bytes());
            p.extend_from_slice(&size.to_be_bytes());
        }
        p.resize(p.len().next_multiple_of(4), 0);
        p
    }

    fn start(&mut self, p: &[u8]) -> u8 {
        if p[..4] != [1, 2, 3, 4] {
            return UNSUPPORTED;
        }
        let (slot, remove, part) = (p[4], p[5], &p[8..16]);
        let new = &p[16..56];
        let number = u16::from_le_bytes([new[2], new[3]]);
        let areas = |h: &[u8]| -> Vec<(u8, u8, u8)> {
            h[16..40].chunks(3).take_while(|a| a[0] != 0).map(|a| (a[0], a[1], a[2])).collect()
        };
        self.loaded.retain(|(place, _, h)| {
            remove & 1 << place == 0
                && u16::from_le_bytes([h[2], h[3]]) != number
                && !areas(new).iter().any(|a| {
                    a.0 < 0x80
                        && areas(h).iter().any(|b| a.0 == b.0 && overlaps(a.1 as u32, a.2 as u32, b.1 as u32, b.2 as u32))
                })
        });
        if part[2] == 0 {
            return OK;
        }
        let data: Vec<u8> = (0..part[2] as usize).flat_map(|n| self.page(part[0], part[1] as usize + n)).collect();
        if CRC.checksum(&data).to_le_bytes() != part[4..8] {
            return BAD_MODULE;
        }
        if self.start_status != OK {
            self.failed |= 1 << (number % 64);
            return self.start_status;
        }
        let place = (0..8).find(|n| self.loaded.iter().all(|m| m.0 != *n)).unwrap();
        self.loaded.push((place, slot, data));
        OK
    }

    fn numbers(&self) -> Vec<u16> {
        let mut n: Vec<u16> = self.loaded.iter().map(|m| u16::from_le_bytes([m.2[2], m.2[3]])).collect();
        n.sort();
        n
    }
}

impl Rom for Mock {
    fn send(&mut self, message_type: u8, p: &[u8]) -> io::Result<(u8, Vec<u8>)> {
        self.sent.push(message_type);
        if self.lost_at == Some(message_type) {
            return Err(io::Error::new(io::ErrorKind::NotConnected, "lost"));
        }
        Ok(match message_type {
            MODULE_INFO => (OK, self.info()),
            MODULE_LIST => {
                let mut r = self.failed.to_le_bytes().to_vec();
                r.extend_from_slice(&[44, 0, 0, 0]);
                let mut listed: Vec<_> = self.loaded.iter().filter(|m| m.0 >= p[0]).collect();
                listed.sort_by_key(|m| m.0);
                for (place, slot, h) in listed {
                    r.extend_from_slice(&[*place, *slot, 0, 0]);
                    r.extend_from_slice(&h[..KEPT]);
                }
                (OK, r)
            }
            MODULE_WRITE => {
                assert!(p[0] >= self.slot && p[0] < self.slot + self.slots, "slot {}", p[0]);
                assert_eq!((p.len() - 8) % 256, 0);
                for (i, page) in p[8..].chunks(256).enumerate() {
                    let n = p[1] as usize + i;
                    let mut page = page.to_vec();
                    if self.damages && i == 0 {
                        page[KEPT] ^= 1;
                    }
                    self.pages.insert((p[0] + (n / SLOT_PAGES) as u8, n % SLOT_PAGES), page);
                }
                let loaded = u16::from_le_bytes([p[4], p[5]]);
                if let Some(m) = self.loaded.iter_mut().find(|m| m.0 == p[2]) {
                    let old = u16::from_le_bytes([m.2[10], m.2[11]]);
                    m.2[10..12].copy_from_slice(&(old | loaded).to_le_bytes());
                }
                (OK, Vec::new())
            }
            MODULE_START => (self.start(p), Vec::new()),
            _ => panic!("request {message_type:#04x}"),
        })
    }

    fn started(&mut self) -> io::Result<()> {
        self.started += 1;
        Ok(())
    }

    fn max_data(&self) -> usize {
        self.max_data
    }
}

fn wanted(job: Job) -> Wanted<'static> {
    Wanted { system: "c64", shares_ram: false, job, models: &["73,CBM DOS V2.6 1541,00,00"], drive: "8", command: "read-disk" }
}

fn row(name: &'static str, uses: Use, required: bool) -> Row {
    Row { name, uses, required, requests: 0 }
}

const DRIVE: Use = Use::Models(&["1541"]);

fn go(rom: &mut Mock, table: &[Row], files: &[(&str, &str, &[u8])], job: Job) -> Result<(), String> {
    load_from(rom, &wanted(job), table, files).map_err(|e| e.to_string())
}

#[test]
fn relocates_as_the_assembler_does() {
    let file = File::parse(C64).unwrap();
    let table = |number, table| Group { number, major: 1, minor: 0, table };
    let info = Info {
        build: [0; 4],
        slot: 0,
        slots: 0,
        slot_pages: 32,
        places: 8,
        groups: vec![table(1, 0x12FB), table(2, 0x2400)],
        areas: Vec::new(),
    };
    let at = Place { page: 0x9C, variables: 0x9C9F, zero_page: 0x54, under: 0, slot: 0, slots: 0, in_slot: false, remove: 0 };
    let mut image = relocate(&file, &info, &at).unwrap();
    image[6..10].fill(0);
    let mut expected = C64_AT.to_vec();
    expected[6..10].fill(0);
    assert_eq!(image, expected);
}

#[test]
fn variables_are_after_the_code_at_every_page() {
    let list = List { failed: [0; 8], modules: Vec::new() };
    let mut tested = 0;
    for (name, system, bytes) in FILES {
        let file = File::parse(bytes).unwrap();
        for page in 1..=0xFF - file.ram_pages as u16 {
            let area = |kind, address, size| Area { kind, address, size };
            let info = Info {
                build: [0; 4],
                slot: 1,
                slots: 4,
                slot_pages: 32,
                places: 8,
                groups: Vec::new(),
                areas: vec![
                    area(AREA_RAM, page << 8, (file.ram_pages as u16) << 8),
                    area(AREA_UNDER, 0xA000, 0x2000),
                    area(AREA_ZERO_PAGE, 0x40, 0x40),
                ],
            };
            let at = place(&info, &list, &file, true, false).unwrap();
            assert_eq!(at.page as u16, page);
            assert_eq!(at.variables as usize, page as usize * 256 + file.code_len, "{name} on {system} at page {page:#04x}");
            assert!(file.code_len + file.variables as usize <= file.ram_pages as usize * 256, "{name} on {system}");
            tested += 1;
        }
    }
    assert!(tested > 0);
}

#[test]
fn damaged_file() {
    let mut b = C64.to_vec();
    let n = b.len() - 100;
    b[n] ^= 1;
    assert!(File::parse(&b).is_none());
    assert!(File::parse(&C64[..50]).is_none());
}

#[test]
fn sends_parts_as_jobs_need_them() {
    let table = [row("test", DRIVE, false)];
    let files: &[(&str, &str, &[u8])] = &[("test", "c64", C64)];
    let mut rom = Mock::c64();
    go(&mut rom, &table, files, Job::Read).unwrap();
    assert_eq!(rom.numbers(), [0xFF03]);
    // The last pages of the area, and the part for reading.
    let header = &rom.loaded[0].2;
    assert_eq!(header[10..12], [1, 0]);
    assert_eq!(header[16..19], [AREA_RAM, 0x9D, 2]);
    assert_eq!(rom.started, 1);
    rom.sent.clear();
    go(&mut rom, &table, files, Job::Write).unwrap();
    assert_eq!(rom.sent, [MODULE_INFO, MODULE_LIST, MODULE_LIST, MODULE_WRITE]);
    assert_eq!(rom.loaded[0].2[10..12], [3, 0]);
    // The part is where its record has it.
    let h = &rom.loaded[0].2;
    let record = &h[h[15] as usize + 8..][..8];
    let data = rom.page(record[0], record[1] as usize);
    assert_eq!(CRC.checksum(&data).to_le_bytes(), record[4..8]);
    rom.sent.clear();
    go(&mut rom, &table, files, Job::Write).unwrap();
    assert_eq!(rom.sent, [MODULE_INFO, MODULE_LIST, MODULE_LIST]);
}

#[test]
fn another_version_replaces_it() {
    let table = [row("test", DRIVE, false)];
    let (old, new) = (numbered(5, 0), numbered(5, 1));
    let mut rom = Mock::c64();
    go(&mut rom, &table, &[("test", "c64", &new)], Job::Read).unwrap();
    go(&mut rom, &table, &[("test", "c64", &old)], Job::Read).unwrap();
    assert_eq!(rom.loaded.len(), 1);
    assert_eq!(rom.loaded[0].2[4], 0);
}

#[test]
fn newest_file_that_the_rom_has_the_groups_for() {
    let needs_minor = changed(&numbered(5, 2), |b, _| b[7] = 1);
    let files: &[(&str, &str, &[u8])] = &[("test", "c64.old", C64), ("test", "c64", &needs_minor)];
    let groups = |minor| [1, 2].map(|number| Group { number, major: 1, minor, table: 0 });
    assert_eq!(choose(files, "test", "c64", &groups(0)).unwrap().number(), 0xFF03);
    assert_eq!(choose(files, "test", "c64", &groups(1)).unwrap().number(), 5);
    let newer = [1, 2].map(|number| Group { number, major: 2, minor: 0, table: 0 });
    assert_eq!(choose(files, "test", "c64", &newer).unwrap_err(), Unfit::RomNewer);
    assert_eq!(choose(&files[1..], "test", "c64", &groups(0)).unwrap_err(), Unfit::RomOlder);
    assert_eq!(choose(files, "test", "pet", &groups(0)).unwrap_err(), Unfit::NoFile);
}

#[test]
fn rom_of_another_major_version() {
    let files: &[(&str, &str, &[u8])] = &[("test", "c64", C64)];
    for (major, text) in [(2, "or-dm VERSION is too old for the Disk Manager ROM. Update or-dm."), (0, "The Disk Manager ROM is too old for or-dm VERSION. Update the Disk Manager ROM.")] {
        let mut rom = Mock::c64();
        rom.group_major = major;
        // The ROM does the job.
        go(&mut rom, &[row("test", DRIVE, false)], files, Job::Read).unwrap();
        let e = go(&mut rom, &[row("test", DRIVE, true)], files, Job::Read).unwrap_err();
        assert_eq!(e, text.replace("VERSION", env!("CARGO_PKG_VERSION")));
        assert!(!rom.sent.contains(&MODULE_WRITE) && !rom.sent.contains(&MODULE_START));
    }
}

#[test]
fn session_lost_while_loading() {
    for at in [MODULE_INFO, MODULE_LIST, MODULE_WRITE, MODULE_START] {
        let mut rom = Mock::c64();
        rom.lost_at = Some(at);
        let files: &[(&str, &str, &[u8])] = &[("test", "c64", C64)];
        let e = go(&mut rom, &[row("test", DRIVE, false)], files, Job::Read).unwrap_err();
        assert_eq!(e, "lost");
        assert_eq!(rom.sent.last(), Some(&at), "nothing is sent after it");
        assert!(rom.loaded.is_empty());
    }
}

#[test]
fn wrong_crc_three_times() {
    let mut rom = Mock::c64();
    rom.damages = true;
    let files: &[(&str, &str, &[u8])] = &[("test", "c64", C64)];
    go(&mut rom, &[row("test", DRIVE, false)], files, Job::Read).unwrap();
    assert_eq!(rom.sent.iter().filter(|&&t| t == MODULE_START).count(), 3);
    assert!(rom.loaded.is_empty());
}

#[test]
fn start_that_fails() {
    let mut rom = Mock::c64();
    rom.start_status = DRIVE_ERROR;
    let files: &[(&str, &str, &[u8])] = &[("test", "c64", C64)];
    let table = [row("test", DRIVE, false)];
    go(&mut rom, &table, files, Job::Read).unwrap();
    assert_eq!(rom.sent.iter().filter(|&&t| t == MODULE_START).count(), 1);
    // FAILED has its bit, so it isn't sent again.
    let numbered = numbered(3, 0);
    let mut rom = Mock::c64();
    rom.failed = 1 << 3;
    go(&mut rom, &table, &[("test", "c64", &numbered)], Job::Read).unwrap();
    assert!(!rom.sent.contains(&MODULE_WRITE));
    let table = [row("test", DRIVE, true)];
    let e = go(&mut rom, &table, &[("test", "c64", &numbered)], Job::Read).unwrap_err();
    assert_eq!(e, "8: failed to start the drive code\nReset the C64.");
}

#[test]
fn not_enough_slots_or_ram() {
    let files: &[(&str, &str, &[u8])] = &[("test", "c64", C64)];
    let mut rom = Mock::c64();
    rom.slots = 0;
    go(&mut rom, &[row("test", DRIVE, false)], files, Job::Read).unwrap();
    assert!(!rom.sent.contains(&MODULE_WRITE));
    let e = go(&mut rom, &[row("test", DRIVE, true)], files, Job::Read).unwrap_err();
    assert_eq!(e, "read-disk requires 1 free RAM slots in One ROM. This One ROM has 0");
    let mut rom = Mock::vic20();
    let e = go(&mut rom, &[row("test", DRIVE, true)], files, Job::Read).unwrap_err();
    assert_eq!(e, "read-disk requires 2 free pages of RAM in the C64. This C64 has 0");
}

#[test]
fn a_screen_never_replaces_a_module() {
    let (drive, screen) = (numbered(3, 0), numbered(4, 0));
    let files: &[(&str, &str, &[u8])] = &[("drive", "c64", &drive), ("screen", "c64", &screen)];
    let table = [row("screen", Use::Screen, false), row("drive", DRIVE, false)];
    let mut rom = Mock::c64();
    rom.areas[0] = (AREA_RAM, 0x7400, 0x200);
    go(&mut rom, &table, files, Job::Read).unwrap();
    assert_eq!(rom.numbers(), [3]);
    // With room, both are loaded, and the one that requests use is sent first.
    let mut rom = Mock::c64();
    go(&mut rom, &table, files, Job::Read).unwrap();
    assert_eq!(rom.numbers(), [3, 4]);
    assert_eq!(rom.loaded.iter().find(|m| m.2[2] == 3).unwrap().0, 0);
    // A module for another drive takes the place of the one that is there.
    let other = numbered(6, 0);
    let files: &[(&str, &str, &[u8])] = &[("other", "c64", &other)];
    let mut rom_small = Mock::c64();
    rom_small.areas[0] = (AREA_RAM, 0x7400, 0x200);
    go(&mut rom_small, &table, &[("screen", "c64", &screen)], Job::Read).unwrap();
    go(&mut rom_small, &[row("other", DRIVE, false)], files, Job::Read).unwrap();
    assert_eq!(rom_small.numbers(), [6]);
}

#[test]
fn runs_from_one_rom() {
    let (a, b) = (one_rom(7), one_rom(8));
    let files: &[(&str, &str, &[u8])] = &[("a", "c64", &a), ("b", "c64", &b)];
    let table = [row("a", DRIVE, false), row("b", Use::Screen, false)];
    let mut rom = Mock::vic20();
    // Modules share the window.
    go(&mut rom, &table, files, Job::Read).unwrap();
    assert_eq!(rom.numbers(), [7, 8]);
    let slots: Vec<u8> = rom.loaded.iter().map(|m| m.1).collect();
    // Not the slot before one that a module runs from.
    assert_eq!(slots, [7, 5]);
    assert_eq!(rom.loaded[0].2[16..22], [AREA_VARIABLES, 0xDD, 8, AREA_WINDOW, 0xF2, 1]);
}

#[test]
fn unused_module_that_takes_ram_from_requests() {
    let (screen, other) = (numbered(4, 0), numbered(6, 0));
    let files: &[(&str, &str, &[u8])] = &[("screen", "c64", &screen), ("other", "c64", &other)];
    let mut rom = Mock::c64();
    go(&mut rom, &[row("other", DRIVE, false)], files, Job::Read).unwrap();
    let w = Wanted { shares_ram: true, models: &["73,CBM DOS V10 1581,00,00"], ..wanted(Job::Read) };
    load_from(&mut rom, &w, &[row("screen", Use::Screen, false), row("other", DRIVE, false)], files).unwrap();
    assert_eq!(rom.numbers(), [4]);
}

#[test]
fn one_rom_restarted() {
    let table = [row("test", DRIVE, false)];
    let files: &[(&str, &str, &[u8])] = &[("test", "c64", C64)];
    let mut rom = Mock::c64();
    go(&mut rom, &table, files, Job::Read).unwrap();
    // PART failed, so the ROM cleared the bit.
    rom.loaded[0].2[10] = 0;
    rom.sent.clear();
    go(&mut rom, &table, files, Job::Read).unwrap();
    assert!(rom.sent.contains(&MODULE_WRITE) && !rom.sent.contains(&MODULE_START));
}

#[test]
fn a_1581_has_a_side_in_a_request() {
    let w = Wanted { system: "vic20", shares_ram: true, models: &["73,COPYRIGHT CBM DOS V10 1581,00,00"], ..wanted(Job::Read) };
    // The pages with an 8 KB and a 16 KB expansion, and where the map is.
    for (pages, kind) in [(31, AREA_WINDOW), (63, AREA_RAM)] {
        for before in [false, true] {
            let mut rom = Mock::vic20();
            rom.group_minor = 1;
            rom.areas.push((AREA_RAM, 0x2400, pages << 8));
            if before {
                load_from(&mut rom, &Wanted { models: &[], ..w }, MODULES, FILES).unwrap();
                assert_eq!(rom.loaded[0].2[AREAS_AT], AREA_RAM);
            }
            load_from(&mut rom, &w, MODULES, FILES).unwrap();
            assert_eq!(rom.numbers(), [2, 0xFF02], "{pages} {before}");
            let map = rom.loaded.iter().find(|m| m.2[3] == 0xFF).unwrap();
            assert!(map.2[AREAS_AT..].chunks(3).any(|a| a[0] == kind), "{pages} {before}");
        }
    }
}

#[test]
fn both_commodore_drives_in_a_command() {
    let models: &[&str] = &["73,CBM DOS V2.6 1541,00,00", "73,COPYRIGHT CBM DOS V10 1581,00,00"];
    // A C64 has room for both modules and the map. A VIC-20 with an 8 KB expansion has room for one drive's.
    let mut c64 = Mock::c64();
    c64.areas.push((AREA_UNDER, 0xA000, 0x1000));
    let mut vic20 = Mock::vic20();
    vic20.areas.push((AREA_RAM, 0x2400, 31 << 8));
    for (mut rom, system, numbers) in [(c64, "c64", vec![1, 2, 0xFF02]), (vic20, "vic20", vec![1, 0xFF02])] {
        rom.group_minor = 1;
        for first in models {
            rom.loaded.clear();
            for models in [&[*first][..], models] {
                let w = Wanted { system, shares_ram: system == "vic20", models, ..wanted(Job::Copy) };
                load_from(&mut rom, &w, MODULES, FILES).unwrap();
            }
            assert_eq!(rom.numbers(), numbers, "{system} {first}");
        }
    }
}

#[test]
fn every_module_file() {
    for &(name, system, bytes) in FILES {
        assert!(File::parse(bytes).is_some(), "{name}/{system}");
        assert!(MODULES.iter().any(|r| r.name == name), "{name} has no row");
    }
}

//! Modules: 6502 code that `or-dm` sends to the Disk Manager ROM of a system when
//! a job uses it.
//!
//! A module's files are in `modules/<name>/`, one for each system it is for, and
//! `build.rs` includes them. `rom/modules/module.py` makes a file from its source and
//! has its layout.

use std::io;
use std::sync::OnceLock;

use crc::{CRC_32_ISO_HDLC, Crc};

use crate::layout::Spacing;
use crate::codes::*;

const CRC: Crc<u32> = Crc::<u32>::new(&CRC_32_ISO_HDLC);

include!(concat!(env!("OUT_DIR"), "/module_files.rs"));

/// How far apart the sectors of READ_SET and WRITE_SET are.
#[derive(Clone, Copy)]
pub struct Spacings {
    pub read: Spacing,
    pub write: Spacing,
}

/// The spacings of the module that a drive with MODEL `model` uses on `system`.
pub fn spacings(system: &str, model: &str) -> Option<Spacings> {
    let used = |name: &str| {
        MODULES.iter().any(|r| r.name == name && matches!(r.uses, Use::Models(models) if models.iter().any(|m| model.contains(m))))
    };
    SETS.iter().find(|(name, s, _)| *s == system && used(name)).map(|s| s.2)
}

/// The sectors that a drive with MODEL `model` reads and writes at once. None for a sector.
pub fn side(model: &str) -> Option<u32> {
    let uses = |r: &&Row| matches!(r.uses, Use::Models(m) if m.iter().any(|m| model.contains(m)));
    MODULES.iter().filter(uses).map(|r| r.requests as u32).find(|&n| n != 0)
}

/// What a job does with a disk. A module's part is sent for the jobs that use it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Job {
    Read,
    Write,
    Format,
    Test,
    Copy,
}

impl Job {
    fn mask(self) -> u8 {
        1 << self as u8
    }
}

/// What uses a module.
#[derive(Clone, Copy)]
pub enum Use {
    /// A part of the ROM's Drives screen, for any job on a disk. It's sent after
    /// the modules that requests use, and only into free memory.
    Screen,
    /// A drive with one of these in its MODEL.
    Models(&'static [&'static str]),
}

pub struct Row {
    /// Its directory in `modules/`.
    pub name: &'static str,
    pub uses: Use,
    /// Whether the job can't be done without it.
    pub required: bool,
    /// The pages that a request of its drive should have, where modules and requests share RAM.
    /// A module that can run from its slot does, if there isn't room for them otherwise.
    pub requests: u8,
}

/// A side of a track of a 1581, which the drive reads and writes at once.
const SIDE_1581: u8 = 20;

pub static MODULES: &[Row] = &[
    Row { name: "map", uses: Use::Screen, required: false, requests: 0 },
    // `build.rs` includes the test modules' files.
    #[cfg(or_dm_test_modules)]
    Row { name: "test", uses: Use::Models(&["CBM DOS", "Disk II"]), required: false, requests: 0 },
    // The drive helper.
    Row { name: "helper", uses: Use::Models(&["1541", "1570", "1571"]), required: false, requests: 0 },
    Row { name: "helper1581", uses: Use::Models(&["1581"]), required: false, requests: SIDE_1581 },
];

/// The group numbers, from 1.
const GROUPS: usize = 6;

/// The symbols of a relocation.
const PAGE: u8 = 0;
const ZERO_PAGE: u8 = 1;
const VARIABLES: u8 = 2;
const TABLES: u8 = 3;
const MINORS: u8 = TABLES + GROUPS as u8;
const UNDER: u8 = MINORS + GROUPS as u8;

/// Kinds of a header's area records.
const AREA_RAM: u8 = 1;
const AREA_UNDER: u8 = 2;
const AREA_VARIABLES: u8 = 3;
const AREA_SLOTS: u8 = 4;
const AREA_WINDOW: u8 = 0x80;
const AREA_ZERO_PAGE: u8 = 0x81;

const AREAS_AT: usize = 16;
const AREAS: usize = 8;
/// The bytes of a header that MODULE_START and MODULE_LIST have.
const KEPT: usize = 40;

#[derive(Debug, PartialEq)]
struct Reloc {
    offset: usize,
    symbol: u8,
    high: bool,
    /// The low byte of the address added to a symbol whose high byte this is.
    add: u8,
}

#[derive(Debug)]
struct Part {
    /// Its first page in the module's RAM.
    page: u8,
    pages: u8,
    jobs: u8,
}

/// A module's file.
#[derive(Debug)]
pub struct File {
    requires: Vec<(u8, u8, u8)>,
    ram_pages: u8,
    /// Pages of RAM under One ROM.
    under_pages: u8,
    zero_page: u8,
    variables: u16,
    one_rom: bool,
    parts: Vec<Part>,
    /// The length of the module's own code.
    code_len: usize,
    /// Its own pages, then each part's.
    image: Vec<u8>,
    relocs: Vec<Reloc>,
}

impl File {
    /// None if `b` isn't a module's file with a correct FILE_CRC.
    pub fn parse(b: &[u8]) -> Option<File> {
        let mut at = 0;
        let mut take = |n: usize| {
            let s = b.get(at..at + n)?;
            at += n;
            Some(s)
        };
        // Format 2 has UNDER_PAGES.
        let &[b'M', b'O', b'D', format @ (1 | 2)] = take(4)? else { return None };
        let n = take(1)?[0];
        let requires = (0..n).map(|_| take(3).map(|r| (r[0], r[1], r[2]))).collect::<Option<Vec<_>>>()?;
        let h = take(7)?;
        let (ram_pages, zero_page, variables, one_rom, n) =
            (h[0], h[1], u16::from_le_bytes([h[2], h[3]]), h[4] & 1 != 0, h[5] as usize);
        let code_pages = h[6] as usize;
        let under_pages = if format == 2 { take(1)?[0] } else { 0 };
        let parts = (0..n).map(|_| take(3).map(|p| Part { page: p[0], pages: p[1], jobs: p[2] })).collect::<Option<Vec<_>>>()?;
        let code_len = u16::from_le_bytes(take(2)?.try_into().ok()?) as usize;
        let pages = code_pages + parts.iter().map(|p| p.pages as usize).sum::<usize>();
        let image_at = 4 + 1 + 3 * requires.len() + 7 + (format == 2) as usize + 3 * parts.len() + 2;
        let image = take(pages * 256)?.to_vec();
        let n = u16::from_le_bytes(take(2)?.try_into().ok()?);
        let relocs = (0..n)
            .map(|_| {
                take(5).map(|r| Reloc {
                    offset: u16::from_le_bytes([r[0], r[1]]) as usize,
                    symbol: r[2],
                    high: r[3] != 0,
                    add: r[4],
                })
            })
            .collect::<Option<Vec<_>>>()?;
        if code_len > code_pages * 256 || code_len < KEPT || relocs.iter().any(|r| r.offset >= image.len()) {
            return None;
        }
        let mut whole = b.to_vec();
        whole.get_mut(image_at + 6..image_at + 10)?.fill(0);
        (CRC.checksum(&whole).to_le_bytes() == image[6..10]).then_some(())?;
        Some(File { requires, ram_pages, under_pages, zero_page, variables, one_rom, parts, code_len, image, relocs })
    }

    fn number(&self) -> u16 {
        u16::from_le_bytes([self.image[2], self.image[3]])
    }

    /// Minor, then major, as the header has them.
    fn version(&self) -> (u8, u8) {
        (self.image[5], self.image[4])
    }

    fn crc(&self) -> [u8; 4] {
        self.image[6..10].try_into().unwrap()
    }

    fn code_pages(&self) -> usize {
        self.code_len.div_ceil(256)
    }

    /// The address of its variables when it runs from RAM at `page`.
    fn variables_at(&self, page: u8) -> u16 {
        ((page as u16) << 8) + self.code_len as u16
    }

    fn fits(&self, groups: &[Group]) -> bool {
        self.requires.iter().all(|&(g, major, minor)| {
            groups.iter().any(|r| r.number == g && r.major == major && r.minor >= minor)
        })
    }
}

/// The newest of the files of module `name` for `system` whose groups the ROM has.
/// The error says whether the ROM's version of a group is newer than every file's.
fn choose(files: &[(&str, &str, &[u8])], name: &str, system: &str, groups: &[Group]) -> Result<File, Unfit> {
    let mut newest: Option<File> = None;
    let mut rom_newer = false;
    let mut any = false;
    for (_, _, bytes) in files.iter().filter(|(n, s, _)| *n == name && s.split('.').next() == Some(system)) {
        let Some(file) = File::parse(bytes) else { continue };
        any = true;
        if !file.fits(groups) {
            rom_newer |= file.requires.iter().any(|&(g, major, _)| groups.iter().any(|r| r.number == g && r.major > major));
        } else if newest.as_ref().is_none_or(|n| n.version() < file.version()) {
            newest = Some(file);
        }
    }
    newest.ok_or(match (any, rom_newer) {
        (false, _) => Unfit::NoFile,
        (true, true) => Unfit::RomNewer,
        (true, false) => Unfit::RomOlder,
    })
}

#[derive(Debug, PartialEq)]
enum Unfit {
    NoFile,
    RomOlder,
    RomNewer,
}

/// A group record of MODULE_INFO.
#[derive(Clone, Copy)]
struct Group {
    number: u8,
    major: u8,
    minor: u8,
    table: u16,
}

/// An area record of MODULE_INFO.
#[derive(Clone, Copy)]
struct Area {
    kind: u8,
    address: u16,
    size: u16,
}

struct Info {
    build: [u8; 4],
    slot: u8,
    slots: u8,
    slot_pages: u8,
    places: u8,
    groups: Vec<Group>,
    areas: Vec<Area>,
}

impl Info {
    fn parse(p: &[u8]) -> Option<Info> {
        let h = p.get(..12)?;
        let (groups, group_len, areas, area_len) = (h[8] as usize, h[9] as usize, h[10] as usize, h[11] as usize);
        if group_len < 6 || area_len < 6 {
            return None;
        }
        let groups = (0..groups)
            .map(|i| {
                let r = p.get(12 + i * group_len..12 + i * group_len + 6)?;
                Some(Group { number: r[0], major: r[1], minor: r[2], table: u16::from_be_bytes([r[4], r[5]]) })
            })
            .collect::<Option<Vec<_>>>()?;
        let at = 12 + groups.len() * group_len;
        let areas = (0..areas)
            .map(|i| {
                let r = p.get(at + i * area_len..at + i * area_len + 6)?;
                Some(Area { kind: r[0], address: u16::from_be_bytes([r[2], r[3]]), size: u16::from_be_bytes([r[4], r[5]]) })
            })
            .collect::<Option<Vec<_>>>()?;
        Some(Info {
            build: p[..4].try_into().unwrap(),
            slot: h[4],
            slots: h[5],
            slot_pages: h[6],
            places: h[7],
            groups,
            areas,
        })
    }

    fn areas(&self, kind: u8) -> impl Iterator<Item = &Area> {
        self.areas.iter().filter(move |a| a.kind == kind && a.size != 0)
    }
}

/// A module in MODULE_LIST.
struct Loaded {
    place: u8,
    /// The slot it runs from, or 0.
    slot: u8,
    header: [u8; KEPT],
}

impl Loaded {
    fn number(&self) -> u16 {
        u16::from_le_bytes([self.header[2], self.header[3]])
    }

    fn loaded(&self) -> u16 {
        u16::from_le_bytes([self.header[10], self.header[11]])
    }

    fn areas(&self, kind: u8) -> impl Iterator<Item = (u8, u8)> {
        self.header[AREAS_AT..]
            .as_chunks::<3>()
            .0
            .iter()
            .take_while(|a| a[0] != 0)
            .filter(move |a| a[0] == kind)
            .map(|a| (a[1], a[2]))
    }

    fn same(&self, file: &File) -> bool {
        self.number() == file.number()
            && self.header[4..6] == file.image[4..6]
            && self.header[6..10] == file.crc()
    }
}

struct List {
    failed: [u8; 8],
    modules: Vec<Loaded>,
}

/// Where a module goes.
#[derive(Debug, PartialEq)]
struct Place {
    /// The module's first page in the system's memory.
    page: u8,
    variables: u16,
    zero_page: u8,
    /// Its first page under One ROM, or 0.
    under: u8,
    /// Its first RAM slot and how many.
    slot: u8,
    slots: u8,
    /// Whether it runs from its slot.
    in_slot: bool,
    /// Loaded modules that MODULE_START has to remove by REMOVE.
    remove: u8,
}

#[derive(Debug, PartialEq)]
enum NoRoom {
    /// RAM slots required and there are.
    Slots(u8, u8),
    /// Pages of RAM required and there are.
    Memory(u8, u8),
}

fn overlaps(a: u32, an: u32, b: u32, bn: u32) -> bool {
    a < b + bn && b < a + an
}

/// The position of `n` in the area from `first` of `size`, as high as possible,
/// that replaces the fewest modules, and how many those are.
fn highest(first: u32, size: u32, n: u32, others: &[(u32, u32)]) -> Option<(u32, usize)> {
    let top = (first + size).checked_sub(n)?;
    if top < first {
        return None;
    }
    let cost = |at: u32| others.iter().filter(|&&(f, l)| overlaps(at, n, f, l)).count();
    (first..=top).rev().map(|at| (at, cost(at))).min_by_key(|&(_, c)| c)
}

/// Chooses memory, slots and a place for `file`. `keep` has the loaded modules that
/// the new one's memory can't have. A module that may not replace any gets None
/// instead.
fn place(info: &Info, list: &List, file: &File, may_replace: bool, from_slot: bool) -> Result<Place, NoRoom> {
    // A module with the same number goes anyway.
    let others: Vec<&Loaded> = list.modules.iter().filter(|m| m.number() != file.number()).collect();
    let zero_page = info.areas(AREA_ZERO_PAGE).find(|a| a.size >= file.zero_page as u16);
    let parts: usize = file.parts.iter().map(|p| p.pages as usize).sum();
    let slot_pages = info.slot_pages.max(1) as usize;
    let slots_for = |pages: usize| pages.div_ceil(slot_pages).max(1) as u8;
    let mut taken: Vec<(u32, u32)> = others.iter().flat_map(|m| m.areas(AREA_SLOTS)).map(|(f, n)| (f as u32, n as u32)).collect();
    // MODULE_WRITE to the slot before one that a module runs from removes that module too.
    taken.extend(others.iter().filter(|m| m.slot != 0).map(|m| (m.slot as u32 - 1, 1)));
    let free_slot = |n: u8| highest(info.slot as u32, info.slots as u32, n as u32, &taken);

    let ram = |kind: u8| -> Vec<(u32, u32)> { others.iter().flat_map(|m| m.areas(kind)).map(|(f, n)| (f as u32, n as u32)).collect() };
    let in_ram = zero_page.and_then(|_| {
        let used = ram(AREA_RAM);
        info.areas(AREA_RAM)
            .filter_map(|a| highest((a.address >> 8) as u32, (a.size >> 8) as u32, file.ram_pages as u32, &used))
            .min_by_key(|&(_, c)| c)
    });
    // From RAM with nothing replaced, else from its slot with nothing replaced,
    // else whichever replaces fewer.
    let in_slot = (file.one_rom && file.parts.is_empty()).then(|| {
        let window = info.areas(AREA_WINDOW).find(|a| (a.size >> 8) as usize >= file.code_pages())?;
        let zero = zero_page?;
        let mut used: Vec<(u32, u32)> = Vec::new();
        for m in &others {
            used.extend(m.areas(AREA_VARIABLES).map(|(f, n)| (f as u32, n as u32)));
        }
        let (at, cost) = info
            .areas(AREA_VARIABLES)
            .filter_map(|a| {
                let low = (a.address & 0xFF) as u32;
                let (at, c) = highest(low, a.size as u32, file.variables as u32, &used)?;
                Some(((a.address & 0xFF00) as u32 + at, c))
            })
            .min_by_key(|&(_, c)| c)?;
        Some(((window.address >> 8) as u8, at as u16, zero.address as u8, cost))
    }).flatten();

    let under = if file.under_pages == 0 {
        Some((0, 0))
    } else {
        let used = ram(AREA_UNDER);
        info.areas(AREA_UNDER)
            .filter_map(|a| highest((a.address >> 8) as u32, (a.size >> 8) as u32, file.under_pages as u32, &used))
            .min_by_key(|&(_, c)| c)
    };
    let Some((under, under_cost)) = under else {
        let there = info.areas(AREA_UNDER).map(|a| (a.size >> 8) as u8).max().unwrap_or(0);
        return Err(NoRoom::Memory(file.under_pages, there));
    };

    let ram_cost = in_ram.map(|(_, c)| c);
    let slot_cost = in_slot.map(|(_, _, _, c)| c);
    let use_slot = match (ram_cost, slot_cost) {
        (_, Some(0)) if from_slot => true,
        (Some(0), _) | (Some(_), None) => false,
        (_, Some(0)) | (None, Some(_)) => true,
        (Some(r), Some(s)) => s < r,
        (None, None) => {
            let there = info.areas(AREA_RAM).map(|a| (a.size >> 8) as u8).max().unwrap_or(0);
            return Err(NoRoom::Memory(file.ram_pages, there));
        }
    };
    let n = if use_slot { 1 } else { slots_for(file.code_pages() + parts) };
    let Some((slot, slot_cost)) = free_slot(n) else {
        return Err(NoRoom::Slots(n, info.slots));
    };
    let (page, variables, zero) = if use_slot {
        let (page, variables, zero, _) = in_slot.unwrap();
        (page, variables, zero)
    } else {
        let page = in_ram.unwrap().0 as u8;
        (page, file.variables_at(page), zero_page.unwrap().address as u8)
    };
    let cost = under_cost + if use_slot { slot_cost + in_slot.unwrap().3 } else { slot_cost + in_ram.unwrap().1 };
    let full = others.len() >= info.places as usize;
    if !may_replace && (cost != 0 || full) {
        return Err(NoRoom::Memory(file.ram_pages, 0));
    }
    // MODULE_START removes what has its memory. With every place taken and nothing
    // removed, one of them has to go.
    let mut remove = 0;
    if full && cost == 0 && !list.modules.iter().any(|m| m.number() == file.number()) {
        remove = 1 << others.first().map_or(0, |m| m.place);
    }
    Ok(Place { page, variables, zero_page: zero, under: under as u8, slot: slot as u8, slots: n, in_slot: use_slot, remove })
}

/// The module's pages with the addresses of `at` written into them.
fn relocate(file: &File, info: &Info, at: &Place) -> Option<Vec<u8>> {
    let group = |g: u8| info.groups.iter().find(|r| r.number == g);
    let mut image = file.image.clone();
    for r in &file.relocs {
        // The values the source was assembled with, which rom/modules/module.py has.
        let (value, base): (u16, u16) = match r.symbol {
            PAGE => (at.page as u16, 0x70),
            ZERO_PAGE => (at.zero_page as u16, 0x40),
            VARIABLES => (at.variables, 0x7000),
            UNDER => (at.under as u16, 0xA0),
            s if s < MINORS => (group(s - TABLES + 1).map_or(0, |g| g.table), 0x1000 + 0x100 * (s - TABLES) as u16),
            s if s < MINORS + GROUPS as u8 => (group(s - MINORS + 1).map_or(0, |g| g.minor as u16), 0),
            _ => return None,
        };
        let delta = match (r.high, r.symbol) {
            (false, _) => (value as u8).wrapping_sub(base as u8),
            (true, _) => {
                let carry = (value as u8).checked_add(r.add).is_none();
                ((value >> 8) as u8).wrapping_sub((base >> 8) as u8).wrapping_add(carry as u8)
            }
        };
        let b = image.get_mut(r.offset)?;
        *b = b.wrapping_add(delta);
    }
    Some(image)
}

/// A part record and the pages it describes.
fn part_record(slot: u8, slot_page: u8, pages: u8, page: u8, data: &[u8]) -> [u8; 8] {
    let c = CRC.checksum(data).to_le_bytes();
    [slot, slot_page, pages, page, c[0], c[1], c[2], c[3]]
}

static COMMAND: OnceLock<String> = OnceLock::new();

/// Sets the command that messages have.
pub fn set_command(name: &str) {
    let _ = COMMAND.set(name.to_string());
}

pub fn command() -> &'static str {
    COMMAND.get().map_or("or-dm", String::as_str)
}

/// The requests that load a module, and what follows each MODULE_START.
pub trait Rom {
    /// Sends a request and returns its STATUS and payload.
    fn send(&mut self, message_type: u8, payload: &[u8]) -> io::Result<(u8, Vec<u8>)>;
    /// Sends IDENTIFY for each drive in use, and GET_CAPABILITIES.
    fn started(&mut self) -> io::Result<()>;
    fn max_data(&self) -> usize;
}

/// The job and drive that modules are loaded for.
pub struct Wanted<'a> {
    /// MACHINE's name in the module files. See `system.rs`.
    pub system: &'a str,
    /// Whether requests use the RAM that no loaded module has, so a module that
    /// the job doesn't use makes MAX_DATA smaller.
    pub shares_ram: bool,
    pub job: Job,
    /// MODEL of that drive, and of each other drive that the command has used.
    pub models: &'a [&'a str],
    /// The drive's name in messages.
    pub drive: &'a str,
    /// The command, for messages.
    pub command: &'a str,
}

/// The errors of a module that the job requires.
#[derive(Debug, PartialEq)]
enum Failure {
    Slots(u8, u8),
    Memory(u8, u8),
    RomOlder,
    RomNewer,
    Start(u8),
}

impl Failure {
    fn error(&self, w: &Wanted) -> io::Error {
        let (command, drive, system) = (w.command, w.drive, w.system.to_ascii_uppercase());
        let client = env!("CARGO_PKG_VERSION");
        io::Error::other(match self {
            Failure::Slots(n, has) => {
                format!("{command} requires {n} free RAM slots in One ROM. This One ROM has {has}")
            }
            Failure::Memory(n, has) => {
                format!("{command} requires {n} free pages of RAM in the {system}. This {system} has {has}")
            }
            Failure::RomOlder => {
                format!("The Disk Manager ROM is too old for or-dm {client}. Update the Disk Manager ROM.")
            }
            Failure::RomNewer => format!("or-dm {client} is too old for the Disk Manager ROM. Update or-dm."),
            Failure::Start(_) => format!("{drive}: failed to start the drive code\nReset the {system}."),
        })
    }
}

fn bad(what: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, format!("protocol error: {what}"))
}

/// Sends a request that has to succeed.
fn ok(rom: &mut dyn Rom, message_type: u8, payload: &[u8]) -> io::Result<Vec<u8>> {
    match rom.send(message_type, payload)? {
        (OK, p) => Ok(p),
        (s, _) => Err(bad(&format!("request {message_type:#04x} failed with status {s:#04x}"))),
    }
}

fn module_info(rom: &mut dyn Rom) -> io::Result<Info> {
    Info::parse(&ok(rom, MODULE_INFO, &[])?).ok_or_else(|| bad("MODULE_INFO's response is too short"))
}

fn module_list(rom: &mut dyn Rom) -> io::Result<List> {
    let mut list = List { failed: [0; 8], modules: Vec::new() };
    let mut first = 0;
    loop {
        let p = ok(rom, MODULE_LIST, &[first, 0, 0, 0])?;
        let h = p.get(..12).ok_or_else(|| bad("MODULE_LIST's response is too short"))?;
        list.failed = h[..8].try_into().unwrap();
        let len = (h[8] as usize).max(4 + KEPT);
        let entries: Vec<&[u8]> = p[12..].chunks_exact(len).collect();
        let Some(last) = entries.last() else { return Ok(list) };
        let next = last[0].saturating_add(1);
        if next <= first {
            return Err(bad("MODULE_LIST goes back"));
        }
        list.modules.extend(entries.iter().map(|e| Loaded { place: e[0], slot: e[1], header: e[4..4 + KEPT].try_into().unwrap() }));
        first = next;
    }
}

/// MODULE_START without a module, which removes those in `remove`.
fn unload(rom: &mut dyn Rom, build: [u8; 4], remove: u8) -> io::Result<()> {
    let mut p = [0; 56];
    p[..4].copy_from_slice(&build);
    p[5] = remove;
    ok(rom, MODULE_START, &p)?;
    rom.started()
}

/// The pages of a MODULE_WRITE.
fn write(rom: &mut dyn Rom, at: (u8, u8), place: u8, image: bool, loaded: u16, pages: &[u8], slot_pages: usize) -> io::Result<()> {
    let per = (rom.max_data() / 256).clamp(1, 16);
    let (mut slot, mut page) = (at.0, at.1 as usize);
    let n = pages.len().div_ceil(256 * per);
    for (i, chunk) in pages.chunks(256 * per).enumerate() {
        let mut p = vec![slot, page as u8, place, (image && i == 0) as u8];
        // The bits are set once all of the pages are there.
        p.extend_from_slice(&(if i + 1 == n { loaded } else { 0 }).to_le_bytes());
        p.extend_from_slice(&[0, 0]);
        p.extend_from_slice(chunk);
        ok(rom, MODULE_WRITE, &p)?;
        page += chunk.len() / 256;
        while page >= slot_pages {
            page -= slot_pages;
            slot += 1;
        }
    }
    Ok(())
}

/// The slot and page of page `n` of a module whose first slot is `first`.
fn slot_page(first: u8, n: usize, slot_pages: usize) -> (u8, u8) {
    (first + (n / slot_pages) as u8, (n % slot_pages) as u8)
}

/// Sends the parts that the job uses of a module that is loaded.
fn send_parts(rom: &mut dyn Rom, info: &Info, loaded: &Loaded, file: &File, job: Job) -> io::Result<()> {
    let Some((first, _)) = loaded.areas(AREA_SLOTS).next() else { return Ok(()) };
    let at = Place {
        page: loaded.areas(AREA_RAM).next().map_or(0, |(p, _)| p),
        variables: 0,
        zero_page: loaded.areas(AREA_ZERO_PAGE).next().map_or(0, |(p, _)| p),
        under: loaded.areas(AREA_UNDER).next().map_or(0, |(p, _)| p),
        slot: first,
        slots: 0,
        in_slot: false,
        remove: 0,
    };
    let at = Place { variables: file.variables_at(at.page), ..at };
    let image = relocate(file, info, &at).ok_or_else(|| bad("a module's file is damaged"))?;
    let slot_pages = info.slot_pages.max(1) as usize;
    let mut n = file.code_pages();
    for (i, part) in file.parts.iter().enumerate() {
        let data = &image[n * 256..(n + part.pages as usize) * 256];
        if part.jobs & job.mask() != 0 && loaded.loaded() & 1 << i == 0 {
            write(rom, slot_page(first, n, slot_pages), loaded.place, false, 1 << i, data, slot_pages)?;
        }
        n += part.pages as usize;
    }
    Ok(())
}

/// Sends one module and starts it. None if it can't be, and the job can be done
/// without it.
fn load_one(
    rom: &mut dyn Rom,
    files: &[(&str, &str, &[u8])],
    row: &Row,
    w: &Wanted,
    kept: &[u16],
    from_slot: bool,
) -> io::Result<Option<u16>> {
    let fail = |f: Failure| if row.required { Err(f.error(w)) } else { Ok(None) };
    let may_replace = !matches!(row.uses, Use::Screen);
    let mut tries = 0;
    loop {
        let info = module_info(rom)?;
        let list = module_list(rom)?;
        let file = match choose(files, row.name, w.system, &info.groups) {
            Ok(file) => file,
            Err(Unfit::NoFile) => return Ok(None),
            Err(Unfit::RomOlder) => return fail(Failure::RomOlder),
            Err(Unfit::RomNewer) => return fail(Failure::RomNewer),
        };
        let number = file.number();
        if number < 64 && bit(&list.failed, number as usize) {
            return fail(Failure::Start(0));
        }
        if let Some(loaded) = list.modules.iter().find(|m| m.same(&file)) {
            send_parts(rom, &info, loaded, &file, w.job)?;
            return Ok(Some(number));
        }
        let at = match place(&info, &list, &file, may_replace, from_slot) {
            Ok(at) => at,
            Err(NoRoom::Slots(n, has)) => return fail(Failure::Slots(n, has)),
            Err(NoRoom::Memory(n, has)) => return fail(Failure::Memory(n, has)),
        };
        // A module of this job never replaces another of this job.
        if list.modules.iter().any(|m| kept.contains(&m.number()) && replaces(m, &file, &at)) {
            return fail(Failure::Memory(file.ram_pages, 0));
        }
        match send(rom, &info, &file, &at, w.job)? {
            OK => {
                rom.started()?;
                return Ok(Some(number));
            }
            s => {
                rom.started()?;
                tries += 1;
                // BAD_MODULE is a wrong CRC-32, and UNSUPPORTED another build of
                // the ROM.
                if !matches!(s, BAD_MODULE | UNSUPPORTED) || tries == 3 {
                    return fail(Failure::Start(s));
                }
            }
        }
    }
}

/// Whether MODULE_START of `file` at `at` removes `m`.
fn replaces(m: &Loaded, file: &File, at: &Place) -> bool {
    let hit = |kind, first: u32, n: u32| m.areas(kind).any(|(f, l)| overlaps(first, n, f as u32, l as u32));
    at.remove & 1 << m.place != 0
        || hit(AREA_SLOTS, at.slot as u32, at.slots as u32)
        || !at.in_slot && hit(AREA_RAM, at.page as u32, file.ram_pages as u32)
        || hit(AREA_UNDER, at.under as u32, file.under_pages as u32)
        || at.in_slot && hit(AREA_VARIABLES, (at.variables & 0xFF) as u32, file.variables as u32)
}

/// MODULE_WRITE and MODULE_START of a module at `at`. Returns START's STATUS.
fn send(rom: &mut dyn Rom, info: &Info, file: &File, at: &Place, job: Job) -> io::Result<u8> {
    let image = relocate(file, info, at).ok_or_else(|| bad("a module's file is damaged"))?;
    let slot_pages = info.slot_pages.max(1) as usize;
    let code_pages = file.code_pages();

    let mut header = image[..code_pages * 256].to_vec();
    let mut areas: Vec<[u8; 3]> = Vec::new();
    if at.in_slot {
        areas.push([AREA_VARIABLES, at.variables as u8, file.variables as u8]);
        areas.push([AREA_WINDOW, at.page, code_pages as u8]);
    } else {
        areas.push([AREA_RAM, at.page, file.ram_pages]);
    }
    if file.under_pages != 0 {
        areas.push([AREA_UNDER, at.under, file.under_pages]);
    }
    areas.push([AREA_ZERO_PAGE, at.zero_page, file.zero_page]);
    if at.in_slot || !file.parts.is_empty() {
        areas.push([AREA_SLOTS, at.slot, at.slots]);
    }
    areas.truncate(AREAS);
    header[AREAS_AT..AREAS_AT + 3 * AREAS].fill(0);
    header[AREAS_AT..AREAS_AT + 3 * areas.len()].copy_from_slice(areas.concat().as_slice());

    // The part records, and LOADED for the parts sent now.
    let parts_at = header[15] as usize;
    let mut n = code_pages;
    let mut loaded = 0u16;
    let mut parts = Vec::new();
    for (i, part) in file.parts.iter().enumerate() {
        let (slot, page) = slot_page(at.slot, n, slot_pages);
        let data = &image[n * 256..(n + part.pages as usize) * 256];
        let record = part_record(slot, page, part.pages, at.page + part.page, data);
        header
            .get_mut(parts_at + 8 * i..parts_at + 8 * i + 8)
            .ok_or_else(|| bad("a module's file is damaged"))?
            .copy_from_slice(&record);
        if part.jobs & job.mask() != 0 {
            loaded |= 1 << i;
            parts.push((slot, page, data));
        }
        n += part.pages as usize;
    }
    header[10..12].copy_from_slice(&loaded.to_le_bytes());

    // A module that runs from its slot is at the offset there that it runs at.
    let (slot, page) = if at.in_slot { (at.slot, (at.page as usize % slot_pages) as u8) } else { (at.slot, 0) };
    write(rom, (slot, page), 0xFF, at.in_slot, 0, &header, slot_pages)?;
    for (slot, page, data) in parts {
        write(rom, (slot, page), 0xFF, false, 0, data, slot_pages)?;
    }
    let mut p = [0; 56];
    p[..4].copy_from_slice(&info.build);
    p[4] = if at.in_slot { at.slot } else { 0 };
    p[5] = at.remove;
    p[8..16].copy_from_slice(&part_record(slot, page, code_pages as u8, at.page, &header));
    p[16..].copy_from_slice(&header[..KEPT]);
    Ok(rom.send(MODULE_START, &p)?.0)
}

/// Loads the modules that the job and drive use. The ROM has to support MODULE_INFO.
pub fn load(rom: &mut dyn Rom, w: &Wanted) -> io::Result<()> {
    load_from(rom, w, MODULES, FILES)
}

fn load_from(rom: &mut dyn Rom, w: &Wanted, table: &[Row], files: &[(&str, &str, &[u8])]) -> io::Result<()> {
    let used = |r: &&Row| match r.uses {
        Use::Screen => true,
        Use::Models(models) => models.iter().any(|m| w.models.iter().any(|d| d.contains(m))),
    };
    let has_file = |r: &&Row| files.iter().any(|(n, s, _)| *n == r.name && s.split('.').next() == Some(w.system));
    let mut rows: Vec<&Row> = table.iter().filter(used).filter(has_file).collect();
    // Modules that requests use go first.
    rows.sort_by_key(|r| matches!(r.uses, Use::Screen));
    if rows.is_empty() && !w.shares_ram {
        return Ok(());
    }
    let mut from_slot = false;
    if w.shares_ram {
        let info = module_info(rom)?;
        let wanted: Vec<File> = rows.iter().filter_map(|r| choose(files, r.name, w.system, &info.groups).ok()).collect();
        let requests = rows.iter().map(|r| r.requests as usize).max().unwrap_or(0);
        let room = info.areas(AREA_RAM).map(|a| (a.size >> 8) as usize).max().unwrap_or(0);
        from_slot = requests != 0 && wanted.iter().map(|f| f.ram_pages as usize).sum::<usize>() + requests > room;
        let stays = |m: &Loaded| wanted.iter().any(|f| f.number() == m.number() && !(from_slot && f.one_rom));
        let remove = module_list(rom)?
            .modules
            .iter()
            .filter(|m| !stays(m) && m.areas(AREA_RAM).next().is_some())
            .fold(0, |bits, m| bits | 1 << m.place);
        if remove != 0 {
            unload(rom, info.build, remove)?;
        }
    }
    let mut kept = Vec::new();
    for row in rows {
        kept.extend(load_one(rom, files, row, w, &kept, from_slot)?);
    }
    Ok(())
}

#[cfg(test)]
#[path = "modules_tests.rs"]
mod tests;

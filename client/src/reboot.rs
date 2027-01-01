//! The reboot command. It puts the Disk Manager ROM in suspend mode, so its
//! image can be replaced while it runs, programs One ROM with the image and
//! writes the reboot instruction into the live image.
//!
//! The image replaces the running Disk Manager ROM's. That can be in another slot
//! than the one One ROM boots with, which then has a bootloader that selects it.
//! One ROM serves the slot it boots with after it is programmed, so it is made to
//! serve the new image before the instruction is written.

use std::collections::BTreeMap;
use std::hash::{BuildHasher, RandomState};
use std::io::{self, Write};
use std::ops::Range;
use std::path::Path;

use onerom_cli::byte_order::{Finding, Intent, SlotCheck};
use onerom_cli::device::select_device;
use onerom_cli::live::{live_access, poke_live};
use onerom_cli::picobootx::{ONEROM_FEAT_SERVE_SLOT, ServeSlotArgs};
use onerom_cli::read_back::read_slot_roms;
use onerom_cli::update::{Rebuilt, SlotImage, boot_slot, build_slot, program, served_slot};
use onerom_cli::usb::{get_caps, read_memory, serve_slot};
use onerom_cli::{Device, Error, Options};
use onerom_config::chip::ChipType;
use onerom_gen::{PAD_BLANK_BYTE, SizeHandling, Transform, apply_transforms};

use crate::codes::LEAVE_CMD_RESP;
use crate::pipe::{Connection, Reason, Suspend, Suspended};

/// Length of the instruction location. A chance match with what is there is
/// negligible.
const VALUE_LEN: usize = 8;

/// A ROM chip that One ROM takes the place of in a machine the Disk Manager ROM
/// runs on.
#[derive(Debug, PartialEq)]
pub struct Chip {
    chip_type: ChipType,
    /// Byte offset of the instruction location in the image. It avoids the parts
    /// the Disk Manager ROM and the machine use. RESTORE puts the image's bytes
    /// back.
    offset: u32,
}

const CHIPS: [Chip; 11] = [
    // An Amiga's Kickstart. It has reset vectors at its start, and a checksum,
    // size and interrupt vectors at its end.
    Chip { chip_type: ChipType::Chip27C200, offset: 0x100 },
    Chip { chip_type: ChipType::Chip27C400, offset: 0x100 },
    // The same as the Amiga A500 rev 5's board has them.
    Chip { chip_type: ChipType::Chip27C400Pin31A17, offset: 0x100 },
    Chip { chip_type: ChipType::Chip27C200Pin31NC, offset: 0x100 },
    // An Apple II's or II Plus's last ROM. In 2 KB the command page is after the offset.
    Chip { chip_type: ChipType::Chip2316, offset: 0x110 },
    // A PET's kernal, or its empty sockets.
    Chip { chip_type: ChipType::Chip2332, offset: 0x300 },
    // A VIC-20's kernal, and a C64's kernal or BASIC. The Disk Manager ROM's
    // command page and back-channel region are before the offset, and a kernal's
    // vectors are at its end.
    Chip { chip_type: ChipType::Chip2364, offset: 0x300 },
    // An Apple IIe's two ROMs.
    Chip { chip_type: ChipType::Chip2764, offset: 0x300 },
    // The one ROM a C64 with a short board has for BASIC and the kernal.
    Chip { chip_type: ChipType::Chip23128, offset: 0x300 },
    // The one ROM of a IIe with a keypad and of a IIc. The first Disk Manager image is in
    // its second 8 KB. A 32 KB ROM has two copies of both, and the machine starts from
    // the first.
    Chip { chip_type: ChipType::Chip27128, offset: 0x2300 },
    Chip { chip_type: ChipType::Chip27256, offset: 0x2300 },
];

/// The command page and the back-channel region of a Disk Manager ROM's image: at
/// the end of an Amiga's, and before the instruction location in any other.
const AMIGA_REGIONS: usize = 0x400;
const REGIONS: usize = 0x300;

/// The size of the smaller Kickstart images. A 512 KB chip has two copies of one.
const SMALL_KICKSTART: usize = 256 * 1024;

impl Chip {
    /// The chip One ROM is set up as. `name` is as the user typed it when
    /// programming One ROM: in either case, and any of the type's names.
    fn of(name: &str) -> Result<&'static Chip, String> {
        let chip_type = ChipType::try_from_str(name);
        let chip = CHIPS.iter().find(|c| Some(c.chip_type) == chip_type);
        chip.ok_or_else(|| {
            // A type with pin 31 wired another way has the name of the type it is.
            let base = |n: &&str| !CHIPS.iter().any(|c| c.chip_type.name() != *n && n.starts_with(c.chip_type.name()));
            let names: Vec<&str> = CHIPS.iter().map(|c| c.chip_type.name()).filter(base).collect();
            let (last, others) = names.split_last().expect("a type");
            format!("One ROM is set up as a {name} ROM. reboot requires a {} or {last} ROM", others.join(", "))
        })
    }

    fn size(&self) -> usize {
        self.chip_type.size_bytes()
    }

    /// The part of the image a running Disk Manager ROM writes to.
    fn regions(&self) -> Range<usize> {
        let (size, offset) = (self.size(), self.offset as usize);
        if self.wide() { size - AMIGA_REGIONS..size } else { offset.saturating_sub(REGIONS)..offset }
    }

    /// Whether `live`, the image One ROM serves, is `stored`, a slot's, with the
    /// changes a running Disk Manager ROM makes.
    fn is_running(&self, stored: &[u8], live: &[u8]) -> bool {
        let size = self.size();
        let regions = self.regions();
        let instruction = self.offset as usize..self.offset as usize + VALUE_LEN;
        let changed = |i: usize| [&regions, &instruction].into_iter().any(|r: &Range<usize>| r.contains(&i));
        stored.len() == size && live.len() == size && (0..size).all(|i| stored[i] == live[i] || changed(i))
    }

    /// Whether it is two bytes wide, so its image can have them in either order.
    fn wide(&self) -> bool {
        self.chip_type.supports_bit_mode(16)
    }

    /// `image` fitted to the chip. A Kickstart image of SMALL_KICKSTART or less is
    /// padded to that, and duplicated in a larger chip. A larger one is padded to
    /// the chip's size. A 16 KB image is duplicated in a 27256. An image for any other
    /// chip must be its size.
    pub fn fit(&self, image: &[u8]) -> Result<Vec<u8>, String> {
        let mut data = image.to_vec();
        if !self.wide() {
            if self.chip_type == ChipType::Chip27256 && data.len() == self.size() / 2 {
                return Ok(data.repeat(2));
            }
            return match data.len() == self.size() {
                true => Ok(data),
                false => {
                    let kb = self.size() / 1024;
                    let half = match self.chip_type == ChipType::Chip27256 {
                        true => format!("{} or ", kb / 2),
                        false => String::new(),
                    };
                    Err(format!("must be {half}{kb} KB for a {} ROM", self.chip_type.name()))
                }
            };
        }
        if data.len() > self.size() {
            return Err(format!("larger than {} KB", self.size() / 1024));
        }
        if data.len() <= SMALL_KICKSTART {
            data.resize(SMALL_KICKSTART, PAD_BLANK_BYTE);
            Ok(data.repeat(self.size() / SMALL_KICKSTART))
        } else {
            data.resize(self.size(), PAD_BLANK_BYTE);
            Ok(data)
        }
    }
}

/// SUSPEND's RAM_SLOT, the One ROM RAM slot RESTORE is written to. One ROM
/// loads the slot it boots with into RAM slot 0.
const RAM_SLOT: u8 = 0;

/// The bytes One ROM serves for `image`, an image fitted to its chip, with
/// `transform`.
fn served_image(image: &[u8], transform: &[Transform]) -> Vec<u8> {
    apply_transforms(image, transform, &SizeHandling::None, PAD_BLANK_BYTE)
        .expect("a fitted image is a whole number of 16-bit words")
        .data
}

/// SUSPEND's request for rebooting into `image`, an image fitted to `chip` that One
/// ROM serves with `transform`. `value` supplies candidate instruction values.
///
/// RESTORE is the bytes One ROM serves at the instruction location.
pub fn request(
    chip: &Chip,
    image: &[u8],
    transform: &[Transform],
    mut value: impl FnMut() -> [u8; VALUE_LEN],
) -> Suspend {
    let served = served_image(image, transform);
    let at = chip.offset as usize;
    let restore = served[at..at + VALUE_LEN].to_vec();
    // A value already at the location would act as soon as the image is
    // served.
    let resume = loop {
        let v = value();
        if v[..] != restore[..] {
            break v;
        }
    };
    let reboot = loop {
        let v = value();
        if v[..] != restore[..] && v != resume {
            break v;
        }
    };
    Suspend {
        cmd_resp: LEAVE_CMD_RESP,
        ram_slot: RAM_SLOT,
        offset: chip.offset,
        resume_value: resume.to_vec(),
        reboot_value: reboot.to_vec(),
        restore,
    }
}

fn random_value() -> [u8; VALUE_LEN] {
    RandomState::new().hash_one(0u8).to_be_bytes()
}

/// The warning from One ROM's byte-order check of the image, worded for
/// `--transform`. `None` when the check passes.
fn byte_order_warning(check: &SlotCheck) -> Option<String> {
    let name = &check.name;
    match (check.intent, check.finding) {
        (Intent::ServeAsIs, Finding::Wrong(saw)) => Some(format!(
            "Warning: {name} starts with {saw}, high byte of each pair first.\n  \
             One ROM needs the low byte of each pair first.  Add --transform swap_bytes."
        )),
        (Intent::ServeSwapped, Finding::Wrong(saw)) => Some(format!(
            "Warning: {name} starts with {saw} and was already the way One\n  \
             ROM needs it.  --transform swap_bytes has swapped it the wrong way round.\n  \
             Remove --transform swap_bytes."
        )),
        _ => None,
    }
}

/// A chip's image in a ROM slot, as One ROM serves it.
struct Image {
    /// The chip's type as the user typed it when programming One ROM.
    chip_type: String,
    data: Vec<u8>,
}

/// Where an image is in One ROM.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Place {
    slot: u8,
    /// The chip's number in a slot with several. None is a slot's only chip.
    chip: Option<u8>,
}

/// The One ROM behind a serial port.
trait OneRom {
    /// The image of each chip in each ROM slot. A slot without an image has none.
    fn slots(&mut self) -> Result<Vec<Vec<Image>>, String>;

    /// The image One ROM serves.
    fn live(&mut self) -> Result<Vec<u8>, String>;

    /// The ROM slot One ROM booted with.
    fn boot_slot(&self) -> Option<u8>;

    /// The ROM slot One ROM reports that it serves. Firmware before 0.8.2 reports
    /// the one it booted with after it has served another.
    fn served_slot(&self) -> Option<u8>;

    /// Fails when One ROM can't serve another slot while it runs.
    fn check_serve(&mut self) -> Result<(), String>;

    /// Fails when the image at `place` can't be replaced by `rom`, or the live
    /// image can't be written for `len` bytes at `offset`.
    fn check(&mut self, place: Place, rom: &Rom, offset: u32, len: usize) -> Result<(), String>;

    /// Programs the image `check` built, and restarts One ROM.
    fn program(&mut self) -> Result<(), String>;

    /// Serves a ROM slot while One ROM runs. The slot is copied to the RAM slot, of
    /// 0 and 1, that isn't served. A One ROM with one RAM slot copies it over that.
    fn serve(&mut self, slot: u8) -> Result<(), String>;

    /// Writes `bytes` at `offset` of the live image.
    fn poke(&mut self, offset: u32, bytes: &[u8]) -> Result<(), String>;
}

/// The running Disk Manager ROM's image, for `new` to replace.
fn find_running(onerom: &mut dyn OneRom, new: &[u8]) -> Result<(Place, &'static Chip), String> {
    let (slots, live) = (onerom.slots()?, onerom.live()?);
    let place = |slot, images: &[Image], n| Place { slot, chip: (images.len() > 1).then_some(n) };
    let chips = |(slot, images)| (0..).zip(images).map(move |(n, image)| (place(slot, images, n), image));
    let images: Vec<(Place, &Image)> = (0..).zip(slots.iter().map(Vec::as_slice)).flat_map(chips).collect();
    let mut found: Vec<(Place, &Chip, &Image)> = Vec::new();
    let mut unsupported = None;
    for &(place, image) in &images {
        match Chip::of(&image.chip_type) {
            Ok(chip) if chip.is_running(&image.data, &live) => found.push((place, chip, image)),
            Ok(_) => {}
            Err(e) => unsupported = Some(e),
        }
    }
    let served = onerom.served_slot();
    let running = match found[..] {
        [only] => Some(only),
        _ => found.iter().find(|(place, ..)| Some(place.slot) == served).copied(),
    };
    let Some((place, chip, image)) = running else {
        let any = images.iter().any(|(_, i)| Chip::of(&i.chip_type).is_ok());
        return Err(unsupported.filter(|_| !any).unwrap_or_else(|| NOT_FOUND.into()));
    };
    // The Disk Manager ROM looks in the slots after its own, and then in those before.
    let distance = |p: &Place| match p.slot.checked_sub(place.slot) {
        Some(n) => n as usize,
        None => slots.len() - (place.slot - p.slot) as usize,
    };
    let own = header(&image.data).map(|(number, _)| number);
    let mut others = BTreeMap::new();
    for (at, other) in &images {
        if let Some((number, build)) = header(&other.data)
            && Some(number) != own
            && other.data != image.data
            && image.data.windows(build.len()).any(|w| w == build)
        {
            let nearest = others.entry(number).or_insert(*at);
            *nearest = std::cmp::min_by_key(*nearest, *at, distance);
        }
    }
    // reboot replaces the first image with one that isn't the Disk Manager ROM's, for
    // example a PET's kernal. A C64's or VIC-20's images can't be told from other ROMs.
    if !others.is_empty() && (!has_mark(&image.data, chip) || header(new).is_some() || has_mark(new, chip)) {
        return Err(several_images(others.into_values().chain([place]).collect()));
    }
    Ok((place, chip))
}

/// The error for a Disk Manager ROM in several images, which reboot doesn't replace.
fn several_images(mut places: Vec<Place>) -> String {
    places.sort_by_key(|p| (p.slot, p.chip));
    let mut slots: Vec<u8> = places.iter().map(|p| p.slot).collect();
    slots.dedup();
    let list = |numbers: &[u8]| {
        let numbers: Vec<String> = numbers.iter().map(u8::to_string).collect();
        let (last, others) = numbers.split_last().expect("several images");
        format!("{} and {last}", others.join(", "))
    };
    let place = match slots[..] {
        [slot] => {
            let chips: Vec<u8> = places.iter().filter_map(|p| p.chip).collect();
            format!("slot {slot}, chips {}", list(&chips))
        }
        _ => format!("slots {}", list(&slots)),
    };
    format!("The Disk Manager ROM is in {place}. Use onerom update slot to replace them.")
}

const NOT_FOUND: &str = "Failed to find the ROM slot the Disk Manager ROM is running from.";

/// Whether an image has the mark of a PET's or an Apple II's first image, the start of
/// the signature in the others' headers.
fn has_mark(image: &[u8], chip: &Chip) -> bool {
    const MARK: &[u8] = b"ORDM";
    header(image).is_none() && image.get(chip.offset as usize..).is_some_and(|i| i.starts_with(MARK))
}

/// The number and the build of an image that isn't a Disk Manager ROM's first. The
/// first has the build in it without a header. A 16 KB image that has the first and
/// another in it has the other's.
fn header(image: &[u8]) -> Option<(u8, &[u8])> {
    const SIGNATURE: &[u8] = b"ORDMIMG";
    const BUILD_LEN: usize = 4;
    // After the command page and back-channel region, or at the start of an image that
    // is only read from RAM.
    [REGIONS, 0].iter().find_map(|&at| {
        let (number, rest) = image.get(at..)?.strip_prefix(SIGNATURE)?.split_first()?;
        Some((*number, rest.get(..BUILD_LEN)?))
    })
}

/// One ROM, reached with One ROM's CLI library and selected by the USB serial
/// number of its serial port.
struct Library {
    runtime: tokio::runtime::Runtime,
    options: Options,
    rebuilt: Option<Rebuilt>,
}

impl Library {
    fn find(port: &str) -> Result<Self, String> {
        let serial_number = usb_serial_number(port)?;
        let runtime = tokio::runtime::Runtime::new().map_err(|e| e.to_string())?;
        let mut options = Options::default();
        let device = runtime
            .block_on(select_device(Some(&serial_number), &options))
            .map_err(|e| format!("{port}: {e}"))?;
        options.device = Some(device);
        Ok(Self {
            runtime,
            options,
            rebuilt: None,
        })
    }

    fn device(&self) -> &Device {
        self.options.device.as_ref().expect("selected by find")
    }
}

const NO_SLOT: &str = "Failed to read the ROM slot One ROM booted with.";

impl OneRom for Library {
    fn slots(&mut self) -> Result<Vec<Vec<Image>>, String> {
        let device = self.device();
        let views = device.onerom().ok_or(NO_SLOT)?.slots().filter(|s| s.user_index.is_some());
        views
            .enumerate()
            .map(|(slot, view)| {
                let types = view.roms().map(|rom| rom.rom_type.into_owned());
                match self.runtime.block_on(read_slot_roms(device, slot)) {
                    Ok(roms) => Ok(types.zip(roms).map(|(chip_type, data)| Image { chip_type, data }).collect()),
                    Err(Error::NoImage { .. }) => Ok(Vec::new()),
                    Err(e) => Err(e.to_string()),
                }
            })
            .collect()
    }

    fn live(&mut self) -> Result<Vec<u8>, String> {
        let device = self.device();
        live_access(device, 0, None)
            .and_then(|(address, len)| self.runtime.block_on(read_memory(device, address, len)))
            .map_err(|e| format!("Failed to read One ROM's live image: {e}."))
    }

    fn boot_slot(&self) -> Option<u8> {
        self.device().onerom().and_then(boot_slot)
    }

    fn served_slot(&self) -> Option<u8> {
        self.device().onerom().and_then(served_slot)
    }

    // The checks that serve_slot makes, without serving a slot.
    fn check_serve(&mut self) -> Result<(), String> {
        /// The version of the USB plugin's commands that SERVE_SLOT was added in.
        const SERVE_SLOT_MINOR: u8 = 3;
        let device = self.device();
        let error = match self.runtime.block_on(get_caps(device)) {
            Ok(caps) if caps.ext_minor < SERVE_SLOT_MINOR => Error::PluginTooOldForSlotSwitch(device.to_string()),
            Ok(caps) if !caps.has_feature(ONEROM_FEAT_SERVE_SLOT) => Error::FirmwareTooOldForSlotSwitch(device.to_string()),
            Ok(_) => return Ok(()),
            // One from before it had a command for its version.
            Err(Error::PluginTooOldForGpio(name)) => Error::PluginTooOldForSlotSwitch(name),
            Err(e) => e,
        };
        Err(error.to_string())
    }

    fn check(&mut self, place: Place, rom: &Rom, offset: u32, len: usize) -> Result<(), String> {
        live_access(self.device(), offset, Some(len as u32))
            .map_err(|e| format!("Failed to write One ROM's live image: {e}."))?;
        let rebuilt = self
            .runtime
            .block_on(build_slot(
                &self.options,
                place.slot,
                place.chip,
                SlotImage::Data { data: rom.data, name: rom.name },
                rom.transform,
                SizeHandling::None,
                false,
                |own| {
                    if let Some(warning) = own.and_then(byte_order_warning) {
                        eprintln!("{warning}");
                    }
                },
            ))
            .map_err(|e| e.to_string())?;
        self.rebuilt = Some(rebuilt);
        Ok(())
    }

    fn program(&mut self) -> Result<(), String> {
        let rebuilt = self.rebuilt.take().expect("built by check");
        self.runtime
            .block_on(program(&mut self.options, rebuilt))
            .map_err(|e| e.to_string())?;
        if !self.device().is_running() {
            return Err("One ROM failed to restart after programming.".into());
        }
        Ok(())
    }

    fn serve(&mut self, slot: u8) -> Result<(), String> {
        // The Disk Manager ROM was served with the settings of the slot One ROM
        // booted with, and the machine is running from its own RAM.
        let args = ServeSlotArgs { flash_slot: slot, allow_mismatch: true, allow_overwrite: true };
        self.runtime.block_on(serve_slot(self.device(), args)).map_err(|e| e.to_string())
    }

    fn poke(&mut self, offset: u32, bytes: &[u8]) -> Result<(), String> {
        self.runtime
            .block_on(poke_live(self.device(), offset, bytes))
            .map_err(|e| format!("Failed to write the reboot instruction: {e}."))
    }
}

/// The USB serial number of the device behind the serial port `port`.
fn usb_serial_number(port: &str) -> Result<String, String> {
    let ports = serialport::available_ports().map_err(|e| format!("{port}: {e}"))?;
    // A path to the port through a link, for example /dev/serial/by-id on
    // Linux, is matched by where it leads.
    let real = std::fs::canonicalize(port).ok();
    let same = |name: &str| {
        if cfg!(windows) {
            name.eq_ignore_ascii_case(port)
        } else {
            name == port || real.as_deref() == Some(Path::new(name))
        }
    };
    let info = ports
        .into_iter()
        .find(|p| same(&p.port_name))
        .ok_or_else(|| format!("{port}: not a USB serial port"))?;
    match info.port_type {
        serialport::SerialPortType::UsbPort(u) => u.serial_number.ok_or_else(|| format!("{port}: no USB serial number")),
        _ => Err(format!("{port}: not a USB serial port")),
    }
}

/// Runs the reboot command. With `swap_bytes`, One ROM serves `image` with
/// the bytes of each 16-bit word swapped.
pub fn run(port: &str, image: &Path, swap_bytes: bool) -> Result<(), String> {
    let data = std::fs::read(image).map_err(|e| format!("{}: {}", image.display(), crate::text::os(&e)))?;
    let mut onerom = Library::find(port)?;
    let (place, chip) = find_running(&mut onerom, &data)?;
    if swap_bytes && !chip.wide() {
        return Err("--transform swap_bytes requires a 16-bit ROM".into());
    }
    let data = chip.fit(&data).map_err(|e| format!("{}: {e}", image.display()))?;
    let transform = if swap_bytes { vec![Transform::SwapBytes] } else { Vec::new() };
    let request = request(chip, &data, &transform, random_value);
    let name = image.file_name().map_or_else(|| image.display().to_string(), |n| n.to_string_lossy().into_owned());
    let rom = Rom {
        data: &data,
        name: &name,
        transform: &transform,
    };
    reboot(&mut onerom, || Connection::open(port).inspect(Connection::keep), place, &request, &rom, &mut io::stdout())
}

/// The image `reboot` programs.
struct Rom<'a> {
    data: &'a [u8],
    name: &'a str,
    transform: &'a [Transform],
}

/// The message for a SUSPEND that failed, on one line with `reason`.
fn suspend_failed(reason: &str) -> String {
    let stop = if reason.ends_with('.') { "" } else { "." };
    format!("Failed to suspend the Disk Manager ROM. {reason}{stop}")
}

/// Checks that One ROM restarted with the slot at `place`.
fn check_restarted(onerom: &dyn OneRom, place: Place, rom: &Rom) -> Result<(), String> {
    let served = onerom.served_slot().ok_or("Failed to read the ROM slot One ROM restarted with.")?;
    if served != place.slot {
        return Err(format!(
            "One ROM restarted from slot {served}. {} is in slot {}.\n\
             The image select jumpers may have changed since One ROM last booted.",
            rom.name, place.slot
        ));
    }
    Ok(())
}

/// Has One ROM serve the slot at `place`, from RAM slot 0. It restarts with that RAM
/// slot, and each call to serve uses the other one if there are two.
fn serve(onerom: &mut dyn OneRom, place: Place, rom: &Rom) -> Result<(), String> {
    onerom.serve(place.slot)?;
    onerom.serve(place.slot)?;
    if onerom.live()? != served_image(rom.data, rom.transform) {
        return Err(format!("One ROM failed to serve {} from slot {}.", rom.name, place.slot));
    }
    Ok(())
}

/// Checks One ROM, suspends the Disk Manager ROM, closes the serial port,
/// programs One ROM with `rom` at `place` and writes the reboot instruction.
fn reboot(
    onerom: &mut dyn OneRom,
    open: impl FnOnce() -> io::Result<Connection>,
    place: Place,
    request: &Suspend,
    rom: &Rom,
    out: &mut dyn Write,
) -> Result<(), String> {
    let in_boot_slot = place.slot == onerom.boot_slot().ok_or(NO_SLOT)?;
    if !in_boot_slot {
        onerom.check_serve()?;
    }
    onerom.check(place, rom, request.offset, request.reboot_value.len())?;
    let c = open().map_err(|e| e.to_string())?;
    c.session().map_err(|e| e.to_string())?;
    let e = match c.suspend(request) {
        Ok(Suspended::Yes) => None,
        Ok(Suspended::NotExecuted) => Some(suspend_failed("No response")),
        Err(e) => Some(suspend_failed(&e.to_string())),
    };
    if let Some(e) = e {
        c.bye(Reason::Error, &e);
        return Err(e);
    }
    let machine = c.machine();
    c.close();
    writeln!(out, "Programming One ROM...").map_err(|e| e.to_string())?;
    out.flush().map_err(|e| e.to_string())?;
    onerom
        .program()
        .and_then(|()| if in_boot_slot { check_restarted(onerom, place, rom) } else { serve(onerom, place, rom) })
        .and_then(|()| onerom.poke(request.offset, &request.reboot_value))
        .map_err(|e| format!("{e}\nReset the {machine} and One ROM."))?;
    writeln!(out, "Rebooting the {machine} into {}...", rom.name).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn image(len: usize) -> Vec<u8> {
        (0..len).map(|i| (i % 251) as u8).collect()
    }

    /// A value source returning `values` in turn.
    fn values(values: Vec<[u8; 8]>) -> impl FnMut() -> [u8; 8] {
        let mut it = values.into_iter();
        move || it.next().expect("enough values")
    }

    fn amiga_chip() -> &'static Chip {
        Chip::of("27C400").unwrap()
    }

    #[test]
    fn an_image_is_fitted_to_the_rom_chip() {
        let fit = |image: &[u8]| amiga_chip().fit(image);
        let small = image(100 * 1024);
        let fitted = fit(&small).unwrap();
        assert_eq!(fitted.len(), 512 * 1024);
        assert_eq!(fitted[..100 * 1024], small[..]);
        assert!(fitted[100 * 1024..256 * 1024].iter().all(|&b| b == PAD_BLANK_BYTE));
        assert_eq!(fitted[..256 * 1024], fitted[256 * 1024..]);

        let half = image(256 * 1024);
        assert_eq!(fit(&half).unwrap(), [half.clone(), half].concat());

        let large = image(300 * 1024);
        let fitted = fit(&large).unwrap();
        assert_eq!(fitted[..300 * 1024], large[..]);
        assert!(fitted[300 * 1024..].iter().all(|&b| b == PAD_BLANK_BYTE));

        let whole = image(512 * 1024);
        assert_eq!(fit(&whole).unwrap(), whole);

        assert_eq!(fit(&image(512 * 1024 + 2)).unwrap_err(), "larger than 512 KB");
    }

    #[test]
    fn a_commodore_image_is_the_size_of_the_rom_chip() {
        for (kind, size, why) in [("2332", 4096, "must be 4 KB for a 2332 ROM"), ("2364", 8192, "must be 8 KB for a 2364 ROM"), ("2764", 8192, "must be 8 KB for a 2764 ROM"), ("23128", 16384, "must be 16 KB for a 23128 ROM")] {
            let chip = Chip::of(kind).unwrap();
            let whole = image(size);
            assert_eq!(chip.fit(&whole).unwrap(), whole);
            for wrong in [0, size / 2, size - 1, size + 1, 2 * size] {
                assert_eq!(chip.fit(&image(wrong)).unwrap_err(), why);
            }
            let r = request(chip, &whole, &[], random_value);
            assert_eq!((r.offset, r.restore), (0x300, whole[0x300..0x308].to_vec()));
        }
    }

    /// One ROM has the chip's name as the user typed it.
    #[test]
    fn a_chip_has_every_name_one_rom_accepts() {
        for chip in &CHIPS {
            for name in chip.chip_type.aliases() {
                for typed in [name.to_string(), name.to_lowercase(), name.to_uppercase()] {
                    assert_eq!(Chip::of(&typed), Ok(chip), "{typed}");
                }
            }
        }
        // The one in the instructions for programming One ROM.
        assert_eq!(Chip::of("27c400"), Ok(amiga_chip()));
        assert!(CHIPS.iter().any(|c| c.chip_type.aliases().len() > 1), "a chip with more than one name");
        // Every other chip One ROM can be.
        for other in onerom_config::chip::CHIP_TYPES.iter().filter(|t| CHIPS.iter().all(|c| c.chip_type != **t)) {
            let name = other.name();
            let want = format!("One ROM is set up as a {name} ROM. reboot requires a 27C200, 27C400, 2316, 2332, 2364, 2764, 23128, 27128 or 27256 ROM");
            assert_eq!(Chip::of(name).unwrap_err(), want);
        }
        assert_eq!(Chip::of("nonsense").unwrap_err(), "One ROM is set up as a nonsense ROM. reboot requires a 27C200, 27C400, 2316, 2332, 2364, 2764, 23128, 27128 or 27256 ROM");
    }

    #[test]
    fn a_256_kb_chip_has_one_copy_of_a_kickstart_image() {
        for kind in ["27C200", "27C200Pin31NC"] {
            let chip = Chip::of(kind).unwrap();
            for len in [100 * 1024, 200 * 1024, 256 * 1024] {
                let img = image(len);
                let fitted = chip.fit(&img).unwrap();
                assert_eq!(fitted.len(), 256 * 1024);
                assert_eq!(fitted[..len], img[..]);
                assert!(fitted[len..].iter().all(|&b| b == PAD_BLANK_BYTE));
            }
            for len in [256 * 1024 + 2, 512 * 1024] {
                assert_eq!(chip.fit(&image(len)).unwrap_err(), "larger than 256 KB");
            }
        }
        // Every Amiga chip has the same instruction location.
        assert!(CHIPS.iter().filter(|c| c.wide()).all(|c| c.offset == 0x100));
        assert_eq!(CHIPS.iter().filter(|c| c.wide()).count(), 4);
    }

    #[test]
    fn suspend_request_from_an_image() {
        let mut img = image(512 * 1024);
        img[0x100..0x108].copy_from_slice(b"KICKSTAR");
        let r = request(amiga_chip(), &img, &[], values(vec![*b"RESUME01", *b"REBOOT01"]));
        let mut want = vec![LEAVE_CMD_RESP, 0, 0, 0, 0, 0, 0x01, 0x00];
        for field in [b"RESUME01", b"REBOOT01", b"KICKSTAR"] {
            want.extend_from_slice(&[0, 8, 0, 0]);
            want.extend_from_slice(field);
        }
        assert_eq!(r.payload().unwrap(), want);
    }

    /// RESTORE is the bytes One ROM serves, after the transform.
    #[test]
    fn restore_after_swap_bytes() {
        let mut img = image(512 * 1024);
        img[0x100..0x108].copy_from_slice(b"KICKSTAR");
        let r = request(amiga_chip(), &img, &[Transform::SwapBytes], values(vec![[1; 8], [2; 8]]));
        assert_eq!(r.restore, b"IKKCTSRA");
    }

    #[test]
    fn values_differ_from_the_image_and_each_other() {
        let mut img = image(512 * 1024);
        img[0x100..0x108].copy_from_slice(&[7, 8, 7, 8, 7, 8, 7, 8]);
        let served = [8, 7, 8, 7, 8, 7, 8, 7];
        let r = request(amiga_chip(), &img, &[Transform::SwapBytes], values(vec![served, [1; 8], served, [1; 8], [2; 8]]));
        assert_eq!(r.resume_value, [1; 8]);
        assert_eq!(r.reboot_value, [2; 8]);
        assert_eq!(r.restore, served);
    }

    #[test]
    fn random_values_differ() {
        let img = image(512 * 1024);
        let r = request(amiga_chip(), &img, &[], random_value);
        assert_ne!(r.resume_value, r.reboot_value);
        assert_ne!(request(amiga_chip(), &img, &[], random_value).resume_value, r.resume_value);
    }

    #[test]
    fn byte_order_warnings_refer_to_the_option() {
        use onerom_cli::byte_order::Evidence;
        let check = |intent, finding| SlotCheck {
            index: 0,
            name: "kick.rom".into(),
            intent,
            finding,
        };
        let wrong = Finding::Wrong(Evidence::AmigaRomHeader);
        assert_eq!(
            byte_order_warning(&check(Intent::ServeAsIs, wrong)).unwrap(),
            "Warning: kick.rom starts with an Amiga ROM header, high byte of each pair first.\n  \
             One ROM needs the low byte of each pair first.  Add --transform swap_bytes."
        );
        assert_eq!(
            byte_order_warning(&check(Intent::ServeSwapped, wrong)).unwrap(),
            "Warning: kick.rom starts with an Amiga ROM header and was already the way One\n  \
             ROM needs it.  --transform swap_bytes has swapped it the wrong way round.\n  \
             Remove --transform swap_bytes."
        );
        let right = Finding::Right(Evidence::AmigaRomHeader);
        assert_eq!(byte_order_warning(&check(Intent::ServeSwapped, right)), None);
        assert_eq!(byte_order_warning(&check(Intent::ServeAsIs, Finding::Unidentified)), None);
    }

    #[test]
    fn a_port_not_on_usb_fails() {
        let e = usb_serial_number("/dev/null").unwrap_err();
        assert_eq!(e, "/dev/null: not a USB serial port");
    }

    #[cfg(unix)]
    mod with_amiga {
        use super::*;
        use crate::codes::{BYE, GET_CAPABILITIES, HELLO, NOP, SUSPEND};
        use crate::pipe::tests::{Setup, every, sim, types};
        use crate::sim::Action;
        use crate::sim::cbm::Cbm;
        use std::sync::{Arc, Mutex};
        use std::time::{Duration, Instant};

        /// One ROM as far as the reboot command uses it, with its calls recorded. It
        /// replaces One ROM in these tests, which don't test One ROM's library.
        struct Fake {
            slots: Vec<Vec<Image>>,
            /// The image in each RAM slot, and the one that is served.
            ram: Vec<Vec<u8>>,
            active: usize,
            boot: u8,
            served: u8,
            /// Whether it reports a slot it serves after it has booted.
            reports: bool,
            fail_serve: bool,
            fail_check: bool,
            fail_program: bool,
            /// The slot it restarts with, when the jumpers have been changed.
            restarts: Option<u8>,
            built: Option<(Place, Vec<u8>)>,
            calls: Vec<String>,
            /// The image that replaces the running one, where which it is matters.
            new: Vec<u8>,
        }

        impl Fake {
            /// One that booted with slot 0. Each slot has chips of one type.
            fn new(kind: &str, slots: &[&[&[u8]]], ram_slots: usize) -> Self {
                let image = |data: &&[u8]| Image { chip_type: kind.into(), data: data.to_vec() };
                Self {
                    slots: slots.iter().map(|s| s.iter().map(image).collect()).collect(),
                    ram: vec![slots[0][0].to_vec(); ram_slots],
                    active: 0,
                    boot: 0,
                    served: 0,
                    reports: true,
                    fail_serve: false,
                    fail_check: false,
                    fail_program: false,
                    restarts: None,
                    built: None,
                    calls: Vec::new(),
                    new: Vec::new(),
                }
            }

            fn switch(&mut self, slot: u8) {
                self.active = (self.active + 1) % self.ram.len();
                self.ram[self.active] = self.slots[slot as usize][0].data.clone();
                if self.reports {
                    self.served = slot;
                }
            }

            /// A bootloader selects a slot, whose Disk Manager ROM then writes to its
            /// command page and back-channel region.
            fn run_from(mut self, slot: u8) -> Self {
                if slot != self.boot {
                    self.switch(slot);
                }
                let chip = Chip::of(&self.slots[slot as usize][0].chip_type).unwrap();
                let live = &mut self.ram[self.active];
                live[chip.regions()].fill(0x5A);
                live[chip.offset as usize..][..VALUE_LEN].fill(0xA5);
                self
            }

            /// Restarts the machine as the Disk Manager ROM does when it finds the
            /// reboot value: RESTORE is written to its RAM slot. Returns the image the
            /// machine restarts with.
            fn restart_machine(&mut self, suspend: &[u8]) -> &[u8] {
                let field = |at: usize| &suspend[at + 4..at + 4 + VALUE_LEN];
                let offset = u32::from_be_bytes(suspend[4..8].try_into().unwrap()) as usize;
                assert_eq!(&self.ram[self.active][offset..offset + VALUE_LEN], field(20), "the reboot value is served");
                self.ram[suspend[1] as usize][offset..offset + VALUE_LEN].copy_from_slice(field(32));
                &self.ram[self.active]
            }
        }

        impl OneRom for Fake {
            fn slots(&mut self) -> Result<Vec<Vec<Image>>, String> {
                let copy = |i: &Image| Image { chip_type: i.chip_type.clone(), data: i.data.clone() };
                Ok(self.slots.iter().map(|s| s.iter().map(copy).collect()).collect())
            }

            fn live(&mut self) -> Result<Vec<u8>, String> {
                Ok(self.ram[self.active].clone())
            }

            fn boot_slot(&self) -> Option<u8> {
                Some(self.boot)
            }

            fn served_slot(&self) -> Option<u8> {
                Some(self.served)
            }

            fn check_serve(&mut self) -> Result<(), String> {
                self.calls.push("check_serve".into());
                if self.fail_serve { Err("firmware too old".into()) } else { Ok(()) }
            }

            fn check(&mut self, place: Place, rom: &Rom, offset: u32, len: usize) -> Result<(), String> {
                let chip = place.chip.map(|c| format!(" chip {c}")).unwrap_or_default();
                self.calls.push(format!(
                    "check slot {}{chip} {} {} {:?} {offset:#x} {len}",
                    place.slot,
                    rom.name,
                    rom.data.len(),
                    rom.transform
                ));
                if self.fail_check {
                    return Err("check failed".into());
                }
                self.built = Some((place, served_image(rom.data, rom.transform)));
                Ok(())
            }

            fn program(&mut self) -> Result<(), String> {
                self.calls.push("program".into());
                if self.fail_program {
                    return Err("program failed".into());
                }
                let (place, data) = self.built.take().unwrap();
                self.slots[place.slot as usize][place.chip.unwrap_or(0) as usize].data = data;
                self.boot = self.restarts.unwrap_or(self.boot);
                self.served = self.boot;
                self.active = 0;
                self.ram[0] = self.slots[self.boot as usize][0].data.clone();
                Ok(())
            }

            fn serve(&mut self, slot: u8) -> Result<(), String> {
                self.calls.push(format!("serve {slot}"));
                self.switch(slot);
                Ok(())
            }

            fn poke(&mut self, offset: u32, bytes: &[u8]) -> Result<(), String> {
                self.calls.push(format!("poke {offset:#x} {bytes:02x?}"));
                self.ram[self.active][offset as usize..][..bytes.len()].copy_from_slice(bytes);
                Ok(())
            }
        }

        /// Images of a chip's size that differ in every byte.
        fn other_image(size: usize, n: u8) -> Vec<u8> {
            image(size).into_iter().map(|b| b ^ n).collect()
        }

        fn only(kind: &str) -> Fake {
            let size = Chip::of(kind).unwrap().size();
            Fake::new(kind, &[&[&other_image(size, 1)]], 2).run_from(0)
        }

        fn amiga(name: &str, script: impl FnMut(&crate::sim::Request) -> Vec<Action> + Send + 'static) -> (Option<Connection>, Setup) {
            let (port, s) = sim(name, |_| {}, script);
            (Some(Connection::on(port)), s)
        }

        fn run(c: Option<Connection>, onerom: &mut Fake) -> (Result<(), String>, String) {
            let mut out = Vec::new();
            let new = onerom.new.clone();
            let result = find_running(onerom, &new).and_then(|(place, chip)| {
                let data = image(chip.size());
                let transform: &[Transform] = if chip.wide() { &[Transform::SwapBytes] } else { &[] };
                let r = request(chip, &data, transform, values(vec![[1; 8], [2; 8]]));
                let rom = Rom { data: &data, name: "kick.rom", transform };
                reboot(onerom, || Ok(c.expect("the port is opened only to suspend")), place, &r, &rom, &mut out)
            });
            (result, String::from_utf8(out).unwrap())
        }

        /// Reboots a machine whose Disk Manager ROM `onerom` serves. Checks that the
        /// machine restarts with the entire new image, and that every other image is
        /// as it was. Returns the calls to One ROM.
        fn reboots(machine: &'static str, onerom: Fake, place: Place) -> Vec<String> {
            let mut onerom = onerom;
            let suspend = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
            let sent = suspend.clone();
            let name = format!("reboot-slots-{:?}.img", std::thread::current().id());
            let (port, _s) = sim(&name, |c| c.machine = machine, move |r| {
                if r.message_type == SUSPEND {
                    *sent.lock().unwrap() = r.payload.clone();
                }
                vec![]
            });
            let before = onerom.slots().unwrap();
            let (r, out) = run(Some(Connection::on(port)), &mut onerom);
            assert_eq!(r, Ok(()));
            assert_eq!(out, format!("Programming One ROM...\nRebooting the {machine} into kick.rom...\n"));
            let chip = Chip::of(&before[0][0].chip_type).unwrap();
            let transform: &[Transform] = if chip.wide() { &[Transform::SwapBytes] } else { &[] };
            let new = served_image(&image(chip.size()), transform);
            assert!(onerom.restart_machine(&suspend.lock().unwrap()) == new, "the machine restarts with the new image");
            for (slot, images) in (0..).zip(&before) {
                for (n, old) in (0..).zip(images) {
                    let is_place = slot == place.slot && n == place.chip.unwrap_or(0);
                    let want = if is_place { &new } else { &old.data };
                    assert!(onerom.slots[slot as usize][n as usize].data == *want, "slot {slot} chip {n}");
                }
            }
            onerom.calls
        }

        fn fails(onerom: &mut Fake) -> String {
            let before = onerom.slots().unwrap();
            let e = run(None, onerom).0.unwrap_err();
            for (old, new) in before.iter().flatten().zip(onerom.slots.iter().flatten()) {
                assert!(old.data == new.data, "nothing is changed");
            }
            assert!(!onerom.calls.iter().any(|c| c == "program" || c.starts_with("poke")), "{:?}", onerom.calls);
            e
        }

        const POKED: &str = "[02, 02, 02, 02, 02, 02, 02, 02]";

        fn at(slot: u8) -> Place {
            Place { slot, chip: None }
        }

        #[test]
        fn a_bootloaders_slot_is_left_as_it_is() {
            for (machine, kind, offset, transform) in
                [("C64", "23128", "0x300", "[]"), ("VIC-20", "2364", "0x300", "[]"), ("Amiga", "27C400", "0x100", "[SwapBytes]")]
            {
                let size = Chip::of(kind).unwrap().size();
                let [boot, other, dm] = [1, 2, 3].map(|n| other_image(size, n));
                for ram_slots in [1, 2] {
                    let onerom = Fake::new(kind, &[&[&boot], &[&other], &[&dm]], ram_slots).run_from(2);
                    let want = [
                        "check_serve".to_string(),
                        format!("check slot 2 kick.rom {size} {transform} {offset} 8"),
                        "program".into(),
                        "serve 2".into(),
                        "serve 2".into(),
                        format!("poke {offset} {POKED}"),
                    ];
                    assert_eq!(reboots(machine, onerom, at(2)), want);
                    // One that reports the slot it booted with.
                    let mut onerom = Fake::new(kind, &[&[&boot], &[&other], &[&dm]], ram_slots);
                    onerom.reports = false;
                    let onerom = onerom.run_from(2);
                    assert_eq!(onerom.served, 0);
                    assert_eq!(reboots(machine, onerom, at(2)), want);
                }
            }
        }

        /// Firmware before 0.8.2 can't serve the slot after it is programmed.
        #[test]
        fn a_one_rom_that_cannot_serve_another_slot() {
            let [boot, dm] = [1, 2].map(|n| other_image(8192, n));
            let mut onerom = Fake::new("2364", &[&[&boot], &[&dm]], 2);
            (onerom.reports, onerom.fail_serve) = (false, true);
            let mut onerom = onerom.run_from(1);
            assert_eq!(fails(&mut onerom), "firmware too old");
            assert_eq!(onerom.calls, ["check_serve"]);
            // It isn't required without a bootloader.
            let mut onerom = Fake::new("2364", &[&[&boot], &[&dm]], 2);
            (onerom.reports, onerom.fail_serve) = (false, true);
            let calls = reboots("C64", onerom.run_from(0), at(0));
            assert_eq!(calls.last().unwrap(), &format!("poke 0x300 {POKED}"));
            assert!(!calls.iter().any(|c| c.contains("serve")), "{calls:?}");
        }

        #[test]
        fn two_slots_with_the_same_image() {
            let [boot, dm] = [1, 2].map(|n| other_image(8192, n));
            let new = || Fake::new("2364", &[&[&boot], &[&dm], &[&dm]], 2);
            for slot in [1, 2] {
                reboots("C64", new().run_from(slot), at(slot));
            }
            // One ROM reports the bootloader's.
            let mut onerom = new();
            onerom.reports = false;
            assert_eq!(fails(&mut onerom.run_from(2)), NOT_FOUND);
            // Whether or not it can serve another slot, the one it booted with is right.
            let mut onerom = Fake::new("2364", &[&[&dm], &[&dm]], 2);
            onerom.reports = false;
            reboots("C64", onerom.run_from(0), at(0));
        }

        #[test]
        fn no_slot_has_the_running_image() {
            for kind in ["2364", "23128", "27C400", "27C200"] {
                let size = Chip::of(kind).unwrap().size();
                let [boot, dm] = [1, 2].map(|n| other_image(size, n));
                let mut onerom = Fake::new(kind, &[&[&boot], &[&dm]], 2).run_from(1);
                // One byte that the Disk Manager ROM doesn't write.
                onerom.ram[1][size / 2] ^= 1;
                assert_eq!(fails(&mut onerom), NOT_FOUND, "{kind}");
                onerom.ram[1][size / 2] ^= 1;
                assert_eq!(find_running(&mut onerom, &[]).unwrap().0, at(1), "{kind}");
            }
            // Slots of a type a Disk Manager ROM can't be in.
            let mut onerom = Fake::new("2364", &[&[&image(8192)]], 2);
            onerom.slots[0][0].chip_type = "2716".into();
            assert_eq!(fails(&mut onerom), "One ROM is set up as a 2716 ROM. reboot requires a 27C200, 27C400, 2316, 2332, 2364, 2764, 23128, 27128 or 27256 ROM");
        }

        /// The first image has the build at an address the client doesn't have.
        fn first_image(build: &[u8; 4]) -> Vec<u8> {
            let mut b = other_image(8192, 7);
            b[0x1234..0x1238].copy_from_slice(build);
            b
        }

        fn second_image(build: &[u8; 4]) -> Vec<u8> {
            numbered(8192, 0x300, b'2', build)
        }

        /// An image after the first, with its header at `at`.
        fn numbered(size: usize, at: usize, number: u8, build: &[u8; 4]) -> Vec<u8> {
            let mut b = vec![0; size];
            let header = [&b"ORDMIMG"[..], &[number], build].concat();
            b[at..at + header.len()].copy_from_slice(&header);
            b[at + header.len()..].iter_mut().enumerate().for_each(|(i, b)| *b = i as u8);
            b
        }

        fn slots(places: &str) -> String {
            format!("The Disk Manager ROM is in {places}. Use onerom update slot to replace them.")
        }

        #[test]
        fn a_disk_manager_rom_with_two_images() {
            let boot = other_image(8192, 1);
            let (first, second, old) = (first_image(b"BLD1"), second_image(b"BLD1"), second_image(b"BLD0"));
            // In two slots, and in one.
            assert_eq!(fails(&mut Fake::new("2364", &[&[&boot], &[&first], &[&second]], 2).run_from(1)), slots("slots 1 and 2"));
            assert_eq!(fails(&mut Fake::new("2364", &[&[&first], &[&second]], 2).run_from(0)), slots("slots 0 and 1"));
            assert_eq!(fails(&mut Fake::new("2364", &[&[&boot], &[&second], &[&boot], &[&first]], 2).run_from(3)), slots("slots 1 and 3"));
            assert_eq!(fails(&mut Fake::new("2364", &[&[&first, &second]], 2).run_from(0)), slots("slot 0, chips 0 and 1"));
            assert_eq!(
                fails(&mut Fake::new("2364", &[&[&boot, &boot], &[&first, &boot, &second]], 2).run_from(1)),
                slots("slot 1, chips 0 and 2")
            );
            // The one in the same slot, with another copy before it.
            assert_eq!(
                fails(&mut Fake::new("2364", &[&[&boot], &[&second], &[&first, &second]], 2).run_from(2)),
                slots("slot 2, chips 0 and 1")
            );
            // The second image of another build isn't this one's.
            reboots("C64", Fake::new("2364", &[&[&boot], &[&first], &[&old]], 2).run_from(1), at(1));
        }

        /// A PET's, and a later C64's with more than two.
        #[test]
        fn a_disk_manager_rom_with_several_images() {
            for (kind, size, at) in [("2332", 4096, 0), ("2364", 8192, 0x300), ("2364", 8192, 0)] {
                let boot = other_image(size, 1);
                let mut first = other_image(size, 7);
                first[0xC34..0xC38].copy_from_slice(b"BLD1");
                let [two, three, four] = b"234".map(|n| numbered(size, at, n, b"BLD1"));
                let old = numbered(size, at, b'3', b"BLD0");
                let error = |images: &[&Vec<u8>], slot: u8| {
                    let images: Vec<Vec<&[u8]>> = images.iter().map(|i| vec![i.as_slice()]).collect();
                    let images: Vec<&[&[u8]]> = images.iter().map(Vec::as_slice).collect();
                    let mut onerom = Fake::new(kind, &images, 2).run_from(slot);
                    onerom.new = two.clone();
                    fails(&mut onerom)
                };
                assert_eq!(error(&[&boot, &boot, &boot, &boot, &boot, &first, &two, &three, &four], 5), slots("slots 5, 6, 7 and 8"));
                assert_eq!(error(&[&first, &two, &three, &four], 0), slots("slots 0, 1, 2 and 3"));
                // In any order, and with others between them.
                assert_eq!(error(&[&four, &boot, &first, &three, &boot, &two], 2), slots("slots 0, 2, 3 and 5"));
                // One is missing, and one is from another version.
                assert_eq!(error(&[&boot, &first, &two, &four], 1), slots("slots 1, 2 and 3"));
                assert_eq!(error(&[&boot, &first, &two, &old, &four], 1), slots("slots 1, 2 and 4"));
                // With another copy before them, those after the first are the ones with it.
                assert_eq!(error(&[&two, &three, &four, &boot, &first, &two, &three, &four], 4), slots("slots 4, 5, 6 and 7"));
                assert_eq!(error(&[&two, &three, &boot, &first, &four], 3), slots("slots 0, 1, 3 and 4"));
                // In a single slot, and in two.
                let mut onerom = Fake::new(kind, &[&[&boot], &[&first, &two, &three, &four]], 2).run_from(1);
                onerom.new = two.clone();
                assert_eq!(fails(&mut onerom), slots("slot 1, chips 0, 1, 2 and 3"));
                let mut onerom = Fake::new(kind, &[&[&boot], &[&first, &two], &[&three, &four]], 2).run_from(1);
                onerom.new = two.clone();
                assert_eq!(fails(&mut onerom), slots("slots 1 and 2"));
            }
            // A 16 KB image has the first two in it, and a third is in another slot.
            let both = [second_image(b"BLD1"), first_image(b"BLD1")].concat();
            let third = numbered(16384, 0x300, b'3', b"BLD1");
            let mut onerom = Fake::new("23128", &[&[&other_image(16384, 1)], &[&both], &[&third]], 2).run_from(1);
            assert_eq!(fails(&mut onerom), slots("slots 1 and 2"));
        }

        /// A PET or an Apple IIe goes back to BASIC when its own ROM replaces the first
        /// image. The others stay, and any Disk Manager image has to replace them all.
        #[test]
        fn the_machines_own_rom_replaces_a_first_image_with_a_mark() {
            for (machine, kind, size, header_at, mark_at) in
                [("PET", "2332", 4096, 0, 0x300), ("Apple IIe", "2764", 8192, 0x300, 0x300), ("Apple II", "2316", 2048, 0, 0x110)]
            {
                let boot = other_image(size, 1);
                let mut first = other_image(size, 7);
                first[mark_at..mark_at + 4].copy_from_slice(b"ORDM");
                first[size - 100..size - 96].copy_from_slice(b"BLD1");
                let [two, three, four] = b"234".map(|n| numbered(size, header_at, n, b"BLD1"));
                let new = || Fake::new(kind, &[&[&boot], &[&first], &[&two], &[&three], &[&four]], 2).run_from(1);
                let mut onerom = new();
                onerom.new = other_image(size, 9);
                reboots(machine, onerom, at(1));
                for image in [&first, &two, &three, &four] {
                    let mut onerom = new();
                    onerom.new = image.clone();
                    assert_eq!(fails(&mut onerom), slots("slots 1, 2, 3 and 4"));
                }
            }
            // A C64's fails with any image, as its first can't be told from another ROM.
            let (first, second) = (first_image(b"BLD1"), second_image(b"BLD1"));
            let mut onerom = Fake::new("2364", &[&[&first], &[&second]], 2).run_from(0);
            onerom.new = other_image(8192, 9);
            assert_eq!(fails(&mut onerom), slots("slots 0 and 1"));
        }

        /// A 16 KB image has the first and the second in it, so it is one image.
        #[test]
        fn a_disk_manager_rom_in_one_16_kb_image() {
            let whole = |build| [second_image(build), first_image(build)].concat();
            let (boot, dm) = (other_image(16384, 1), whole(b"BLD1"));
            reboots("C64", Fake::new("23128", &[&[&dm]], 2).run_from(0), at(0));
            reboots("C64", Fake::new("23128", &[&[&boot], &[&dm], &[&whole(b"BLD0")], &[&dm]], 2).run_from(1), at(1));
            // The second image alone in another slot isn't used.
            let mut onerom = Fake::new("23128", &[&[&boot], &[&dm], &[&second_image(b"BLD1")]], 2);
            onerom.slots[2][0].chip_type = "2364".into();
            reboots("C64", onerom.run_from(1), at(1));
        }

        /// A IIe with a keypad and a IIc have one ROM, whose 16 KB image is twice in a
        /// 32 KB one. The machine's own ROM and another Disk Manager image replace it.
        #[test]
        fn a_disk_manager_rom_in_an_apple_iics_rom() {
            for (machine, kind, copies) in [("Apple IIe", "27128", 1), ("Apple IIc", "27128", 1), ("Apple IIc", "27256", 2)] {
                let dm = |n| {
                    let mut image = other_image(16384, n);
                    image[0x2300..0x2304].copy_from_slice(b"ORDM");
                    // The second image is in the first 8 KB.
                    image[0x300..0x308].copy_from_slice(b"ORDMIMG2");
                    image.repeat(copies)
                };
                let chip = Chip::of(kind).unwrap();
                let (boot, first, other) = (other_image(chip.size(), 1), dm(2), dm(3));
                for new in [other_image(chip.size(), 9), dm(4), chip.fit(&other_image(16384, 5)).unwrap()] {
                    let mut onerom = Fake::new(kind, &[&[&boot], &[&other], &[&first]], 2).run_from(2);
                    onerom.new = new;
                    reboots(machine, onerom, at(2));
                }
                // A change outside the parts the Disk Manager ROM writes to is another image.
                for changed in [0x1FFF, 0x2308, 0x3FFF] {
                    let mut onerom = Fake::new(kind, &[&[&first]], 2).run_from(0);
                    let active = onerom.active;
                    onerom.ram[active][changed] ^= 1;
                    assert_eq!(fails(&mut onerom), NOT_FOUND, "{kind} {changed:#x}");
                }
            }
            let twice = Chip::of("27256").unwrap().fit(&image(16384)).unwrap();
            assert_eq!(twice, image(16384).repeat(2));
        }

        /// The images this repo's ROMs are built as, when they are there.
        #[test]
        #[ignore = "needs the ROMs built"]
        fn the_repos_own_images() {
            let read = |path: &str| std::fs::read(Path::new(env!("CARGO_MANIFEST_DIR")).join("../rom").join(path)).unwrap();
            let boot = other_image(8192, 1);
            for (machine, first, second) in [
                ("C64", "c64/build/c64_dm_image1.bin", "c64/build/c64_dm_image2.bin"),
                ("VIC-20", "vic20/build/vic20_dm_image1.bin", "vic20/build/vic20_dm_image2.bin"),
            ] {
                let (first, second) = (read(first), read(second));
                let mut onerom = Fake::new("2364", &[&[&boot], &[&first], &[&second]], 2).run_from(1);
                assert_eq!(fails(&mut onerom), slots("slots 1 and 2"));
                reboots(machine, Fake::new("2364", &[&[&boot], &[&first]], 2).run_from(1), at(1));
            }
            for socket in ["9000", "a000", "f000"] {
                let images = [1, 2, 3, 4].map(|n| read(&format!("pet/build/pet_dm_{socket}_image{n}.bin")));
                let [one, two, three, four] = images.each_ref().map(|i| [i.as_slice()]);
                for image in &images {
                    let mut onerom = Fake::new("2332", &[&[&other_image(4096, 1)], &one, &two, &three, &four], 2).run_from(1);
                    onerom.new = image.clone();
                    assert_eq!(fails(&mut onerom), slots("slots 1, 2, 3 and 4"), "{socket}");
                }
                reboots("PET", Fake::new("2332", &[&[&other_image(4096, 1)], &one, &two, &three, &four], 2).run_from(1), at(1));
            }
            let images = [1, 2].map(|n| read(&format!("apple2/build/apple2e_dm_image{n}.bin")));
            let [one, two] = images.each_ref().map(|i| [i.as_slice()]);
            let new = || Fake::new("2764", &[&[&boot], &one, &two], 2).run_from(1);
            for image in &images {
                let mut onerom = new();
                onerom.new = image.clone();
                assert_eq!(fails(&mut onerom), slots("slots 1 and 2"));
            }
            reboots("Apple IIe", new(), at(1));
            let boot = other_image(2048, 1);
            let images = [1, 2, 3, 4, 5, 6, 7, 8].map(|n| read(&format!("apple2/build/apple2_dm_image{n}.bin")));
            let slices = images.each_ref().map(|i| [i.as_slice()]);
            let mut all: Vec<&[&[u8]]> = slices.iter().map(|s| &s[..]).collect();
            let boot = [boot.as_slice()];
            all.insert(0, &boot);
            for image in &images {
                let mut onerom = Fake::new("2316", &all, 2).run_from(1);
                onerom.new = image.clone();
                assert_eq!(fails(&mut onerom), slots("slots 1, 2, 3, 4, 5, 6, 7 and 8"));
            }
            reboots("Apple II", Fake::new("2316", &all, 2).run_from(1), at(1));
            let dm = read("apple2/build/apple2_dm_combined.bin");
            for (machine, kind, copies) in [("Apple IIe", "27128", 1), ("Apple IIc", "27128", 1), ("Apple IIc", "27256", 2)] {
                let (boot, dm) = (other_image(16384 * copies, 1), dm.repeat(copies));
                reboots(machine, Fake::new(kind, &[&[&boot], &[&dm]], 2).run_from(1), at(1));
            }
            let (boot, dm) = (other_image(16384, 1), read("c64/build/c64_dm_combined.bin"));
            reboots("C64", Fake::new("23128", &[&[&boot], &[&dm]], 2).run_from(1), at(1));
        }

        /// Only the chip with the running image is replaced.
        #[test]
        fn a_slot_with_several_roms() {
            let [boot, basic, characters, dm] = [1, 2, 3, 4].map(|n| other_image(8192, n));
            let onerom = Fake::new("2364", &[&[&boot, &basic], &[&dm, &basic, &characters]], 2).run_from(1);
            let place = Place { slot: 1, chip: Some(0) };
            let calls = reboots("C64", onerom, place);
            assert_eq!(calls[1], "check slot 1 chip 0 kick.rom 8192 [] 0x300 8");
        }

        /// A slot without an image, for example a RAM chip's.
        #[test]
        fn a_slot_without_an_image() {
            let [boot, dm] = [1, 2].map(|n| other_image(8192, n));
            reboots("C64", Fake::new("2364", &[&[&boot], &[], &[&dm]], 2).run_from(2), at(2));
        }

        #[test]
        fn one_rom_does_not_serve_the_new_image() {
            let [boot, dm] = [1, 2].map(|n| other_image(8192, n));
            struct Stuck(Fake);
            #[rustfmt::skip]
            impl OneRom for Stuck {
                fn slots(&mut self) -> Result<Vec<Vec<Image>>, String> { self.0.slots() }
                fn live(&mut self) -> Result<Vec<u8>, String> { self.0.live() }
                fn boot_slot(&self) -> Option<u8> { self.0.boot_slot() }
                fn served_slot(&self) -> Option<u8> { self.0.served_slot() }
                fn check_serve(&mut self) -> Result<(), String> { self.0.check_serve() }
                fn check(&mut self, p: Place, rom: &Rom, offset: u32, len: usize) -> Result<(), String> { self.0.check(p, rom, offset, len) }
                fn program(&mut self) -> Result<(), String> { self.0.program() }
                fn serve(&mut self, _: u8) -> Result<(), String> { Ok(()) }
                fn poke(&mut self, offset: u32, bytes: &[u8]) -> Result<(), String> { self.0.poke(offset, bytes) }
            }
            let mut onerom = Stuck(Fake::new("2364", &[&[&boot], &[&dm]], 2).run_from(1));
            let (place, chip) = find_running(&mut onerom, &[]).unwrap();
            let data = image(8192);
            let r = request(chip, &data, &[], random_value);
            let rom = Rom { data: &data, name: "kernal.rom", transform: &[] };
            let (port, _s) = sim("reboot-stuck.img", |c| c.machine = "C64", |_| vec![]);
            let e = reboot(&mut onerom, || Ok(Connection::on(port)), place, &r, &rom, &mut Vec::new()).unwrap_err();
            assert_eq!(e, "One ROM failed to serve kernal.rom from slot 1.\nReset the C64 and One ROM.");
            assert_eq!(onerom.0.calls.last().map(String::as_str), Some("program"), "the instruction isn't written");
        }

        /// As before, with the slot One ROM booted with.
        #[test]
        fn one_rom_restarts_with_another_slot() {
            let [dm, other] = [1, 2].map(|n| other_image(8192, n));
            let mut onerom = Fake::new("2364", &[&[&dm], &[&other]], 2).run_from(0);
            onerom.restarts = Some(1);
            let (port, _s) = sim("reboot-jumpers.img", |c| c.machine = "C64", |_| vec![]);
            let (r, _) = run(Some(Connection::on(port)), &mut onerom);
            let want = "One ROM restarted from slot 1. kick.rom is in slot 0.\n\
                        The image select jumpers may have changed since One ROM last booted.\n\
                        Reset the C64 and One ROM.";
            assert_eq!(r.unwrap_err(), want);
        }

        /// A C64 with `drives` drives. They hang after drive 8 has answered `answers`
        /// requests. A command that uses drive 8 runs before the reboot when `job` is
        /// set. Returns the time the reboot took, and the requests it sent.
        fn reboots_with_hung_drives(drives: usize, answers: usize, job: bool) -> (Duration, Vec<u8>) {
            let mut units: [Option<Cbm>; 4] = Default::default();
            for (n, unit) in units.iter_mut().take(drives).enumerate() {
                *unit = Some(Cbm { hangs_after: (n == 0).then_some(answers), ..Cbm::default() });
            }
            let name = format!("reboot-hung-{drives}-{answers}-{job}.img");
            let cfg = |c: &mut crate::sim::Config| {
                c.drives = [None, None];
                c.machine = "C64";
                c.commodores = Arc::new(Mutex::new(units));
                c.wait_limit = Duration::from_millis(100);
            };
            let (port, s) = sim(&name, cfg, |_| vec![]);
            let c = Connection::on(port);
            if job {
                let e = c.drive("8").err().expect("the drive hangs");
                assert!(e.to_string().contains("drive timeout after"), "{e}");
            }
            let sent = types(&s).len();
            let started = Instant::now();
            let (r, _) = run(Some(c), &mut only("2364"));
            assert_eq!(r, Ok(()));
            (started.elapsed(), types(&s)[sent..].iter().copied().filter(|&t| t != NOP).collect())
        }

        #[test]
        fn hung_drives_and_no_drives() {
            const SENT: [u8; 3] = [HELLO, GET_CAPABILITIES, SUSPEND];
            for (drives, answers, job) in [(0, 0, false), (1, 0, false), (4, 0, false), (1, 0, true)] {
                let (time, sent) = reboots_with_hung_drives(drives, answers, job);
                assert_eq!(sent, SENT, "{drives} {answers} {job}");
                assert!(time < Duration::from_secs(1), "{drives} {answers} {job}: {time:?}");
            }
        }

        /// The Disk Manager ROM runs from One ROM until it responds to SUSPEND, which is
        /// after it has waited for each drive that it had listed.
        #[test]
        fn one_rom_is_not_programmed_while_the_disk_manager_rom_waits_for_drives() {
            for drives in [1, 4] {
                let (time, sent) = reboots_with_hung_drives(drives, 1, true);
                let waited = crate::sim::RELEASE_LIMIT * drives as u32;
                assert!((waited..waited + Duration::from_secs(1)).contains(&time), "{drives}: {time:?}");
                assert_eq!(sent, [HELLO, GET_CAPABILITIES, SUSPEND], "{drives}");
            }
        }

        #[test]
        fn suspends_then_programs_then_writes_the_reboot_value() {
            let (c, s) = amiga("reboot.img", |_| vec![]);
            let mut onerom = only("27C400");
            let (r, out) = run(c, &mut onerom);
            r.unwrap();
            assert_eq!(out, "Programming One ROM...\nRebooting the Amiga into kick.rom...\n");
            assert_eq!(types(&s).last(), Some(&SUSPEND));
            assert_eq!(
                onerom.calls,
                [
                    "check slot 0 kick.rom 524288 [SwapBytes] 0x100 8",
                    "program",
                    "poke 0x100 [02, 02, 02, 02, 02, 02, 02, 02]"
                ]
            );
        }

        /// The Disk Manager ROM's machine is in the messages, and its ROM chip sets
        /// the image's size and the instruction's place.
        #[test]
        fn reboots_each_machine_with_each_chip() {
            for (machine, kind, size, offset) in [
                ("Amiga", "27c400", 512 * 1024, "0x100"),
                ("Amiga", "27C400Pin31A17", 512 * 1024, "0x100"),
                ("Amiga", "27c200", 256 * 1024, "0x100"),
                ("Amiga", "27C200Pin31NC", 256 * 1024, "0x100"),
                ("C64", "2364", 8192, "0x300"),
                ("C64", "23128", 16384, "0x300"),
                ("VIC-20", "2364", 8192, "0x300"),
                ("PET", "2332", 4096, "0x300"),
                ("Apple IIe", "2764", 8192, "0x300"),
                ("Apple II", "2316", 2048, "0x110"),
                ("Apple IIe", "27128", 16384, "0x2300"),
                ("Apple IIc", "27128", 16384, "0x2300"),
                ("Apple IIc", "27256", 32768, "0x2300"),
            ] {
                let start = || {
                    let (port, s) = sim("reboot-cbm.img", |c| c.machine = machine, |_| vec![]);
                    (Some(Connection::on(port)), s)
                };
                let (c, s) = start();
                let mut onerom = only(kind);
                let (r, out) = run(c, &mut onerom);
                r.unwrap();
                assert_eq!(out, format!("Programming One ROM...\nRebooting the {machine} into kick.rom...\n"));
                assert_eq!(types(&s).last(), Some(&SUSPEND));
                let transform = if machine == "Amiga" { "[SwapBytes]" } else { "[]" };
                assert_eq!(onerom.calls[0], format!("check slot 0 kick.rom {size} {transform} {offset} 8"));
                assert_eq!(onerom.calls[2], format!("poke {offset} [02, 02, 02, 02, 02, 02, 02, 02]"));
                assert_eq!(onerom.calls.len(), 3);
                drop(s);

                let (c, _s) = start();
                let mut onerom = Fake { fail_program: true, ..only(kind) };
                let (r, _) = run(c, &mut onerom);
                assert_eq!(r.unwrap_err(), format!("program failed\nReset the {machine} and One ROM."));
            }
            // An Amiga's offset is in the Disk Manager ROM's own part of the image.
            let (port, _s) = sim("reboot-cbm.img", |c| c.machine = "C64", |_| vec![]);
            let (r, _) = run(Some(Connection::on(port)), &mut only("27C400"));
            assert!(r.unwrap_err().ends_with("SUSPEND rejected with BAD_REQUEST."));
        }

        #[test]
        fn nothing_is_sent_when_the_check_fails() {
            let (c, s) = amiga("reboot-check.img", |_| vec![]);
            let mut onerom = Fake { fail_check: true, ..only("27C400") };
            let (r, out) = run(c, &mut onerom);
            assert_eq!(r.unwrap_err(), "check failed");
            assert_eq!(out, "");
            std::thread::sleep(std::time::Duration::from_millis(600));
            assert!(types(&s).is_empty());
            assert_eq!(onerom.calls.len(), 1, "no program or poke");
        }

        #[test]
        fn a_failed_programming_doesnt_write_the_instruction() {
            let (c, _) = amiga("reboot-program.img", |_| vec![]);
            let mut onerom = Fake { fail_program: true, ..only("27C400") };
            let (r, out) = run(c, &mut onerom);
            assert_eq!(r.unwrap_err(), "program failed\nReset the Amiga and One ROM.");
            assert_eq!(out, "Programming One ROM...\n");
            assert_eq!(onerom.calls.last().map(String::as_str), Some("program"));
        }

        #[test]
        fn a_failed_suspend_closes_the_session() {
            let (c, s) = amiga("reboot-bad.img", every(SUSPEND, Action::Status(crate::codes::BAD_REQUEST)));
            let mut onerom = only("27C400");
            let (r, out) = run(c, &mut onerom);
            assert_eq!(r.unwrap_err(), "Failed to suspend the Disk Manager ROM. Disk Manager protocol error: SUSPEND rejected with BAD_REQUEST.");
            assert_eq!(out, "");
            assert_eq!(types(&s).last(), Some(&BYE));
            assert_eq!(onerom.calls.len(), 1, "no program or poke");
        }

        #[test]
        fn a_suspend_without_a_session_fails() {
            let (c, _) = amiga("reboot-nosession.img", every(SUSPEND, Action::Status(crate::codes::NO_SESSION)));
            let mut onerom = only("27C400");
            let (r, out) = run(c, &mut onerom);
            assert_eq!(r.unwrap_err(), "Failed to suspend the Disk Manager ROM. Lost connection to the Amiga. Try again.");
            assert_eq!(out, "");
            assert_eq!(onerom.calls.len(), 1, "no program or poke");
        }

        #[test]
        fn a_suspend_not_executed_fails() {
            let (c, s) = amiga("reboot-ignored.img", every(SUSPEND, Action::Ignore));
            let mut onerom = only("27C400");
            let (r, out) = run(c, &mut onerom);
            assert_eq!(r.unwrap_err(), "Failed to suspend the Disk Manager ROM. No response.");
            assert_eq!(out, "");
            assert_eq!(onerom.calls.len(), 1, "no program or poke");
            // The HELLO after SUSPEND opened a session, which BYE closes.
            let t = types(&s);
            let last_suspend = t.iter().rposition(|&m| m == SUSPEND).unwrap();
            assert_eq!(t[last_suspend + 1], HELLO);
            assert_eq!(t.last(), Some(&BYE));
        }
    }
}

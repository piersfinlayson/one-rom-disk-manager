//! A drive on the retro machine, reached over One ROM's USB serial port with the
//! protocol in PROTOCOL.md.

use crate::system::{Disks, Machine};
use std::collections::{BTreeMap, BTreeSet};
use std::hash::{BuildHasher, RandomState};
use std::io;
use std::sync::{Arc, Weak};
use std::time::Duration;
#[cfg(not(all(test, unix)))]
use std::{sync::Mutex, thread, time::Instant};

use serialport::SerialPort;

use crate::backend::{Backend, Copied, CopyError, Ended, Fault, Media, Pattern, Verified, Written, write_runs};
use crate::cbm_dos::{self, Model, dos_mismatch};
use crate::codes::*;
use crate::frame::{self, HEADER_LEN, Header, MAX_LEN, SOF};
use crate::drive;
use crate::fs::cbm;
use crate::layout::{self, apple, commodore, Access, HARD_DISK_SECTOR, Layout, Run, Track};
use crate::modules::{self, Job};
#[cfg(all(test, unix))]
use crate::sim::clock::{Instant, Mutex, thread};
use crate::{stop, text};

const VERSION: [u8; 2] = [1, 0];

/// or-dm's own version, X.Y.Z.
const CLIENT_VERSION: &str = env!("CARGO_PKG_VERSION");

const T_RESP: Duration = Duration::from_secs(10);
const T_RESP_SHORT: Duration = Duration::from_secs(1);
const MAX_RETRANSMITS: u32 = 2;

fn t_send(len: usize) -> Duration {
    Duration::from_secs(1) + Duration::from_micros(200 * (len as u64 + 20))
}

fn t_payload(len: usize) -> Duration {
    Duration::from_secs(1) + Duration::from_micros(200 * (len as u64 + 4))
}

/// The response timeout for a request.
fn t_resp(message_type: u8) -> Duration {
    match message_type {
        HELLO | NOP | GET_CAPABILITIES | BYE | RESUME | REBOOT => T_RESP_SHORT,
        _ => T_RESP,
    }
}

/// A NOP is sent once no request has been outstanding for this long, well
/// inside T_KEEPALIVE.
const IDLE: Duration = Duration::from_millis(500);

/// Interval at which the output queue is checked while a request is sent.
const SEND_POLL: Duration = Duration::from_millis(1);

/// Bytes of a LIST_DRIVES entry up to the end of GENERATORS.
const DRIVE_ENTRY: usize = 72;

/// Bytes at the start of a drive failure payload, before MESSAGE.
const FAILURE_LEN: usize = 12;

/// The most MAX_DATA can be.
const MAX_DATA_LIMIT: usize = 65516;

/// A drive in the LIST_DRIVES response.
#[derive(Clone, Debug, PartialEq)]
pub struct Drive {
    pub handle: u8,
    /// TYPE. A drive of a type not defined in PROTOCOL.md is read and
    /// written as its ADDRESSING sets.
    pub kind: u8,
    pub addressing: u8,
    /// Its name in messages, which ends with the drive's number in a unit with
    /// two.
    pub name: String,
    /// The drive's number in its unit, DRIVE_NUMBER.
    pub number: u8,
    pub commands: [u8; 16],
    pub generators: [u8; 32],
}

impl Drive {
    /// Whether the drive has removable disks addressed by track.
    fn floppy(&self) -> bool {
        self.addressing == BY_TRACK
    }

    /// Whether it's a drive of 512-byte blocks that a card's ROM controls.
    pub fn is_block(&self) -> bool {
        self.kind == BLOCK_DRIVE
    }

    fn supports(&self, message_type: u8) -> bool {
        bit(&self.commands, message_type as usize)
    }

    /// Whether the Disk Manager ROM has its own code for a Commodore drive in place of the
    /// drive's DOS. It has when the drive has FORMAT_TRACK, or `cylinders`, its CYLINDERS,
    /// isn't 0.
    fn has_own_code(&self, cylinders: u16) -> bool {
        self.kind == COMMODORE_DRIVE && (cylinders > 0 || self.supports(FORMAT_TRACK))
    }
}

/// The bits of READ_SET and WRITE_SET for the sectors `set` of `run`.
fn bits_of(set: &[u32], run: Run) -> Vec<u8> {
    let mut bits = vec![0; run.count.div_ceil(32) as usize * 4];
    set.iter().for_each(|&s| bits[(s - run.first) as usize / 8] |= 1 << ((s - run.first) % 8));
    bits
}

/// The names that `--drive` can have, for each drive the ROM lists. A unit with two
/// drives has two. `none` without any.
fn detected(link: &mut Link) -> String {
    let drives = link.drives().map(<[Drive]>::to_vec).unwrap_or_default();
    let mut names = Vec::new();
    for d in drives {
        let known = matches!(d.addressing, BY_LBA | BY_TRACK);
        match known && identify(link, &d).is_ok_and(|id| id.dual) {
            true => names.extend([format!("{}:0", d.name), format!("{}:1", d.name)]),
            false => names.push(d.name),
        }
    }
    match names.is_empty() {
        true => "none".into(),
        false => names.join(", "),
    }
}

/// A drive's name as its unit, which LIST_DRIVES has, and its number in the unit.
/// Only a drive in a unit with two has one, for example `8:1`.
pub fn unit(name: &str) -> (&str, Option<u8>) {
    match name.split_once(':') {
        Some((unit, "0")) => (unit, Some(0)),
        Some((unit, "1")) => (unit, Some(1)),
        _ => (name, None),
    }
}

/// The error for a unit with two drives where one of them is required.
pub fn dual_drive(unit: &str) -> String {
    format!("{unit}: dual drive. Use {unit}:0 or {unit}:1")
}

/// The number of the drive in `unit` that a path starts with, and the rest of the
/// path. None for a path that doesn't start with the unit's name. The number is
/// None when the path doesn't have one.
pub fn in_unit<'t>(unit: &str, path: &'t str) -> Option<(Option<u8>, &'t str)> {
    let rest = path.strip_prefix(unit)?.strip_prefix(':')?;
    Some(match rest.split_once(':').unwrap_or((rest, "")) {
        ("0", rest) => (Some(0), rest),
        ("1", rest) => (Some(1), rest),
        _ => (None, rest),
    })
}

/// Parses the payload of a LIST_DRIVES response.
fn parse_drives(p: &[u8]) -> io::Result<Vec<Drive>> {
    let mut drives = Vec::new();
    let mut at = 0;
    while at < p.len() {
        let length = p
            .get(at..at + 2)
            .map_or(0, |b| u16::from_be_bytes([b[0], b[1]]) as usize);
        if length < DRIVE_ENTRY || !length.is_multiple_of(4) || at + length > p.len() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("LIST_DRIVES entry of {length} bytes at offset {at}"),
            ));
        }
        let e = &p[at..at + length];
        drives.push(Drive {
            handle: e[2],
            kind: e[3],
            addressing: e[4],
            name: String::from_utf8_lossy(&e[8..24]).trim_end().to_string(),
            number: 0,
            commands: e[24..40].try_into().unwrap(),
            generators: e[40..72].try_into().unwrap(),
        });
        at += length;
    }
    Ok(drives)
}

fn status_name(status: u8) -> String {
    let name = match status {
        OK => "OK",
        BAD_FRAME => "BAD_FRAME",
        UNKNOWN_COMMAND => "UNKNOWN_COMMAND",
        BAD_REQUEST => "BAD_REQUEST",
        NO_SESSION => "NO_SESSION",
        BAD_VERSION => "BAD_VERSION",
        UNSUPPORTED => "UNSUPPORTED",
        SUSPENDED => "SUSPENDED",
        NOT_SUSPENDED => "NOT_SUSPENDED",
        NO_DRIVE => "NO_DRIVE",
        OUT_OF_RANGE => "OUT_OF_RANGE",
        NO_MEDIA => "NO_MEDIA",
        MEDIA_CHANGED => "MEDIA_CHANGED",
        WRITE_PROTECTED => "WRITE_PROTECTED",
        DRIVE_ERROR => "DRIVE_ERROR",
        DRIVE_TIMEOUT => "DRIVE_TIMEOUT",
        TRACK_ERROR => "TRACK_ERROR",
        DRIVE_ABSENT => "DRIVE_ABSENT",
        NO_DATA => "NO_DATA",
        OTHER_FORMAT => "OTHER_FORMAT",
        _ => return format!("status {status:#04x}"),
    };
    name.into()
}

/// A request's name, as PROTOCOL.md writes it.
fn request_name(message_type: u8) -> &'static str {
    match message_type {
        HELLO => "HELLO",
        NOP => "NOP",
        IDENTIFY => "IDENTIFY",
        READ => "READ",
        WRITE => "WRITE",
        WRITE_SET => "WRITE_SET",
        READ_SET => "READ_SET",
        FLUSH => "FLUSH",
        WRITE_TEST_PATTERN => "WRITE_TEST_PATTERN",
        VERIFY_TEST_PATTERN => "VERIFY_TEST_PATTERN",
        BYE => "BYE",
        GET_CAPABILITIES => "GET_CAPABILITIES",
        LIST_DRIVES => "LIST_DRIVES",
        SUSPEND => "SUSPEND",
        RESUME => "RESUME",
        REBOOT => "REBOOT",
        DRIVE_COMMAND => "DRIVE_COMMAND",
        FORMAT_TRACK => "FORMAT_TRACK",
        COPY_TRACK => "COPY_TRACK",
        _ => "request",
    }
}

/// The Disk Manager ROM's reply isn't what PROTOCOL.md defines.
fn protocol_error(what: String) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, format!("Disk Manager protocol error: {what}"))
}

/// The reply to `message_type` has fewer than `len` bytes.
fn too_short(message_type: u8, got: usize, len: usize) -> io::Error {
    protocol_error(format!("{} reply too short: {got} bytes, {len} required", request_name(message_type)))
}

/// The Disk Manager ROM answered `message_type` with a status PROTOCOL.md
/// doesn't define for it.
fn rejected(message_type: u8, status: u8) -> io::Error {
    protocol_error(format!("{} rejected with {}", request_name(message_type), status_name(status)))
}

/// Opens the serial port, asserts DTR and makes writes non-blocking. A
/// pseudo-terminal doesn't have DTR.
#[cfg(unix)]
fn open_port(path: &str) -> io::Result<Box<dyn SerialPort>> {
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::OpenOptionsExt;

    // Nothing else separates a terminal device from a file.
    let probe = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOCTTY)
        .open(path)?;
    if unsafe { libc::isatty(probe.as_raw_fd()) } == 0 {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a serial port"));
    }
    drop(probe);

    // On macOS a baud rate of 0 leaves the speed unset. Setting it fails on a
    // pseudo-terminal.
    let baud = if cfg!(target_os = "macos") {
        0
    } else {
        115_200
    };
    let port = serialport::new(path, baud).open_native()?;
    let fd = port.as_raw_fd();
    if unsafe { libc::ioctl(fd, libc::TIOCMBIS, &libc::TIOCM_DTR) } != 0 {
        let e = io::Error::last_os_error();
        if e.raw_os_error() != Some(libc::ENOTTY) {
            return Err(io::Error::new(e.kind(), format!("can't assert DTR: {}", text::os(&e))));
        }
    }
    set_nonblocking(fd)?;
    Ok(Box::new(port))
}

/// Makes a write return what the port accepts at once rather than block until
/// it accepts every byte.
#[cfg(unix)]
pub(crate) fn set_nonblocking(fd: std::os::fd::RawFd) -> io::Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Opens the serial port and asserts DTR. A write waits no longer than the
/// port timeout.
#[cfg(windows)]
fn open_port(path: &str) -> io::Result<Box<dyn SerialPort>> {
    let mut port = serialport::new(path, 115_200).open()?;
    port.write_data_terminal_ready(true)
        .map_err(|e| io::Error::other(format!("can't assert DTR: {}", text::os(&io::Error::from(e)))))?;
    Ok(port)
}

struct Response {
    status: u8,
    payload: Vec<u8>,
}

/// The error when a request gets no response.
fn stopped(machine: &Machine) -> String {
    format!("The {machine} stopped responding.\nReset the {machine}.")
}

/// How long HELLO is sent without a response before the user is told what's required.
const T_HELLO_WARNING: Duration = Duration::from_secs(5);

/// The result of HELLO.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Hello {
    /// STATUS OK. A session is open and the drives are listed.
    Opened,
    /// STATUS SUSPENDED. The Disk Manager ROM is in suspend mode.
    Suspended,
}

/// The drive a request is for, as a drive failure is reported.
#[derive(Clone, Copy)]
struct Target<'a> {
    drive: &'a Drive,
    /// For a floppy READ or WRITE, the sectors it covers.
    sectors: Option<(&'a Track, Run)>,
}

impl Target<'_> {
    /// The track, and the sector on it, that failed after `done` sectors. A
    /// drive that writes an entire track has no sector. The message of a drive
    /// with its own DOS has the sector, which isn't always the one after `done`
    /// because the Disk Manager ROM chooses the order.
    fn place(&self, done: u32, message: &str, message_type: u8) -> Option<(String, Option<u32>)> {
        self.sectors.map(|(track, run)| {
            // A request for more than one sector of a track with headers has them all.
            let sector = if run.count > 1 { track.sector_with_header(run.first + done) } else { run.first + done };
            let sector = cbm_dos::sector(message, track.number).unwrap_or(track.first_sector as u32 + sector);
            let whole = message_type == FORMAT_TRACK || message_type == WRITE && self.drive.kind == FLOPPY_DRIVE;
            (track.name(), (!whole).then_some(sector))
        })
    }
}

/// The serial port and the session on it.
struct Link {
    /// None once the port has failed.
    port: Option<Box<dyn SerialPort>>,
    session: bool,
    /// Bytes received and not yet consumed.
    rx: Vec<u8>,
    /// When the frame whose header is at the start of `rx` must be complete.
    front_deadline: Option<Instant>,
    seq: u16,
    /// When the last response arrived.
    idle_since: Instant,
    /// The end of the current session, or of the last one.
    ended: Arc<Ended>,
    machine: Machine,
    max_data: usize,
    /// The drives, once a command has used one in this session.
    drives: Option<Vec<Drive>>,
    /// Handles of drives in MEDIA_CHANGED notifications not yet consumed.
    media_changed: BTreeSet<u8>,
    /// Whether SLOW_VIC_20 has been displayed.
    warned: bool,
    /// Handles of drives that keep the map of a disk's free sectors.
    keep_maps: BTreeSet<u8>,
    /// Those the client has written to since they last read the map, with the drive's
    /// number in its unit.
    stale_maps: BTreeSet<(u8, u8)>,
    /// Whether the ROM has modules.
    has_modules: bool,
    /// CYLINDERS of each drive that has been identified in this session, by its handle.
    identified: BTreeMap<u8, u16>,
    /// MODEL of each drive that a job has used in this session.
    models: BTreeSet<String>,
}

impl Link {
    /// The warning for a drive's SLOW_REASON, the first time there is one.
    fn slow_warning(&mut self, slow_reason: u8) -> Option<&'static str> {
        let warning = self.machine.system()?.slow_ram.filter(|_| slow_reason == NOT_ENOUGH_RAM)?;
        (!std::mem::replace(&mut self.warned, true)).then_some(warning)
    }

    fn new(port: Box<dyn SerialPort>) -> Self {
        Self {
            port: Some(port),
            session: false,
            rx: Vec::new(),
            front_deadline: None,
            seq: RandomState::new().hash_one(0u8) as u16,
            idle_since: Instant::now(),
            ended: Arc::default(),
            machine: Machine::default(),
            max_data: 0,
            models: BTreeSet::new(),
            drives: None,
            media_changed: BTreeSet::new(),
            warned: false,
            keep_maps: BTreeSet::new(),
            stale_maps: BTreeSet::new(),
            has_modules: false,
            identified: BTreeMap::new(),
        }
    }

    /// Ends the session and returns the error every later request in it
    /// fails with.
    fn end(&mut self, reason: String) -> io::Error {
        self.session = false;
        self.ended.set(reason);
        self.ended_error()
    }

    /// Ends the session and closes the port.
    fn lose(&mut self, e: io::Error) -> io::Error {
        self.port = None;
        self.end(format!("The serial port failed: {}.\nCheck One ROM's USB cable.", text::os(&e)))
    }

    /// Closes the port. Dropping the link isn't enough, because `keepalive` can
    /// still be using it when the process ends. Linux and macOS then don't let
    /// another program open the port while anything else has it open.
    fn close(&mut self) {
        self.session = false;
        self.port = None;
    }

    fn ended_error(&self) -> io::Error {
        io::Error::new(
            io::ErrorKind::NotConnected,
            self.ended.reason().unwrap_or_default(),
        )
    }

    fn port(&mut self) -> io::Result<&mut Box<dyn SerialPort>> {
        match self.port {
            Some(ref mut p) => Ok(p),
            None => Err(self.ended_error()),
        }
    }

    /// Sends HELLO. With `wait` it is retransmitted every T_RESP_SHORT until
    /// a response arrives. Otherwise it is retransmitted
    /// MAX_RETRANSMITS times and None returned if no response arrives. A session
    /// that opens starts with GET_CAPABILITIES.
    fn hello(&mut self, wait: bool) -> io::Result<Option<Hello>> {
        let mut payload = [0u8; 4];
        payload[..2].copy_from_slice(&VERSION);
        self.session = false;
        self.seq = self.seq.wrapping_add(1);
        let req = frame::encode(HELLO, self.seq, 0, &payload);
        let mut tries = 0;
        let started = Instant::now();
        let mut told = false;
        let r = loop {
            if let Some(r) = self.exchange(&req, HELLO, T_RESP_SHORT)? {
                break r;
            }
            if stop::requested() {
                return Err(io::Error::new(io::ErrorKind::Interrupted, ""));
            }
            if wait && !told && started.elapsed() >= T_HELLO_WARNING {
                eprintln!("The Disk Manager ROM must be running.");
                told = true;
            }
            tries += 1;
            if !wait && tries > MAX_RETRANSMITS {
                return Ok(None);
            }
        };
        let p = &r.payload;
        if let Some(name) = p.get(4..20) {
            self.machine = Machine::new(name);
        }
        match r.status {
            OK if p.len() >= 4 => {}
            OK => return Err(too_short(HELLO, p.len(), 4)),
            SUSPENDED => return Ok(Some(Hello::Suspended)),
            BAD_VERSION if p.len() >= 4 && p[0] < VERSION[0] => {
                return Err(io::Error::other(format!(
                    "The Disk Manager ROM is too old for or-dm {CLIENT_VERSION}. Update the Disk Manager ROM."
                )));
            }
            BAD_VERSION if p.len() >= 4 && p[0] > VERSION[0] => {
                return Err(io::Error::other(format!(
                    "or-dm {CLIENT_VERSION} is too old for the Disk Manager ROM. Update or-dm."
                )));
            }
            s => return Err(rejected(HELLO, s)),
        }
        self.session = true;
        self.ended = Arc::default();
        self.media_changed.clear();
        self.drives = None;
        self.identified.clear();
        self.capabilities()?;
        Ok(Some(Hello::Opened))
    }

    /// Sends GET_CAPABILITIES.
    fn capabilities(&mut self) -> io::Result<()> {
        let caps = self.request(GET_CAPABILITIES, &[], 56, None)?;
        self.has_modules = bit(&caps[..16], MODULE_INFO as usize);
        self.max_data = u32::from_be_bytes(caps[52..56].try_into().unwrap()) as usize;
        if self.max_data > MAX_DATA_LIMIT {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("MAX_DATA {} from the {} is too large", self.max_data, self.machine),
            ));
        }
        Ok(())
    }

    /// Loads the modules that `job` on a drive uses, if the ROM has modules.
    /// A module of another drive that the command uses stays, if there is room for both.
    fn load_modules(&mut self, job: Job, drive: &Drive, model: &str) -> io::Result<()> {
        let Some(system) = self.machine.system().filter(|_| self.has_modules) else { return Ok(()) };
        let Some(name) = self.machine.modules() else { return Ok(()) };
        self.models.insert(model.to_string());
        let models = self.models.clone();
        let wanted = modules::Wanted {
            system: name,
            shares_ram: system.shares_ram,
            job,
            models: &models.iter().map(|m| &m[..]).collect::<Vec<_>>(),
            drive: &drive.name,
            command: modules::command(),
        };
        modules::load(self, &wanted)
    }

    /// The drives, from LIST_DRIVES the first time. It isn't sent until a command uses a
    /// drive, because it fails when a drive has stopped answering.
    fn drives(&mut self) -> io::Result<&[Drive]> {
        if self.drives.is_none() {
            self.drives = Some(self.list_drives()?);
        }
        Ok(self.drives.as_deref().expect("it has just been set"))
    }

    /// Sends LIST_DRIVES until every drive has been listed.
    fn list_drives(&mut self) -> io::Result<Vec<Drive>> {
        let mut drives = Vec::new();
        let mut first = Some(0u8);
        while let Some(handle) = first {
            let list = parse_drives(&self.request(LIST_DRIVES, &[handle, 0, 0, 0], 0, None)?)?;
            first = list.last().and_then(|d| d.handle.checked_add(1));
            // A list that goes back would never end.
            if list.iter().any(|d| d.handle < handle) {
                return Err(protocol_error(format!("LIST_DRIVES from handle {handle} lists a lower one")));
            }
            drives.extend(list);
        }
        Ok(drives)
    }

    /// Records a request that writes to a disk whose map the drive has, or that has the
    /// drive read it.
    fn note_map(&mut self, message_type: u8, p: &[u8]) {
        /// Offsets of DRIVE_NUMBER in ADDRESS and TO_ADDRESS.
        const NUMBER: usize = 11;
        const TO_NUMBER: usize = 19;
        let (drive, stale) = match (message_type, p) {
            (WRITE | WRITE_SET | WRITE_TEST_PATTERN | FORMAT_TRACK, _) => ((p[0], p[NUMBER]), true),
            (COPY_TRACK, _) => ((p[1], p[TO_NUMBER]), true),
            (DRIVE_COMMAND, [handle, _, _, _, _, _, _, _, b'I' | b'N', n @ (b'0' | b'1'), ..]) => ((*handle, n - b'0'), false),
            _ => return,
        };
        if stale && self.keep_maps.contains(&drive.0) {
            self.stale_maps.insert(drive);
        } else if !stale {
            self.stale_maps.remove(&drive);
        }
    }

    /// Has each drive read the map of a disk the client has written to. The drive
    /// would otherwise write the one it had before to the disk.
    fn read_maps(&mut self) {
        for (handle, number) in std::mem::take(&mut self.stale_maps) {
            let command = [b'I', b'0' + number];
            // The disk can have been taken out.
            let _ = self.respond(DRIVE_COMMAND, &command_payload(handle, &command, cbm_dos::LIMIT));
        }
    }

    /// Closes the session with BYE, unless it has already ended. A BYE that
    /// gets no response is retransmitted as any request is, with T_RESP_SHORT.
    fn bye(&mut self, reason: Reason, message: &str) {
        if !self.session || self.port.is_none() {
            return;
        }
        self.read_maps();
        if !self.session {
            return;
        }
        let mut p = [b' '; 44];
        p[0] = reason as u8;
        p[1..4].fill(0);
        for (b, c) in p[4..].iter_mut().zip(message.chars()) {
            *b = match c {
                ' '..='~' => c as u8,
                c if c.is_whitespace() => b' ',
                _ => b'?',
            };
        }
        let _ = self.transact(BYE, &p);
        if self.session {
            self.end("the session was closed".into());
        }
    }

    /// Sends a request and waits for its response. Returns None when it isn't
    /// sent within T_SEND, or the response doesn't arrive, fails its checks or
    /// has STATUS BAD_FRAME.
    fn exchange(&mut self, req: &[u8], message_type: u8, t: Duration) -> io::Result<Option<Response>> {
        let len = req.len().saturating_sub(HEADER_LEN + frame::PCRC_LEN);
        let sent = match self.send(req, len) {
            Ok(sent) => sent,
            Err(e) => return Err(self.lose(e)),
        };
        if !sent {
            return Ok(None);
        }
        let seq = self.seq;
        match self.receive(message_type | RESPONSE, seq, t) {
            Ok(Some(r)) if r.status != BAD_FRAME => {
                self.idle_since = Instant::now();
                Ok(Some(r))
            }
            Ok(_) => Ok(None),
            Err(e) => Err(self.lose(e)),
        }
    }

    /// Sends a new request and returns its response, retransmitting as the
    /// protocol defines. Returns None when the retransmissions are used up.
    fn try_transact(&mut self, message_type: u8, payload: &[u8]) -> io::Result<Option<Response>> {
        self.port()?;
        self.seq = self.seq.wrapping_add(1);
        let req = frame::encode(message_type, self.seq, 0, payload);
        for _ in 0..=MAX_RETRANSMITS {
            if let Some(r) = self.exchange(&req, message_type, t_resp(message_type))? {
                return Ok(Some(r));
            }
        }
        Ok(None)
    }

    /// As `try_transact`, ending the session when the retransmissions are
    /// used up.
    fn transact(&mut self, message_type: u8, payload: &[u8]) -> io::Result<Response> {
        let started = Instant::now();
        match self.try_transact(message_type, payload)? {
            Some(r) => Ok(r),
            None => Err(self.end(self.why_no_response(message_type, payload, started.elapsed()))),
        }
    }

    /// Why a request got no response. The code in a card's ROM controls a block drive, and
    /// the Disk Manager ROM can't stop it when the drive never answers.
    fn why_no_response(&self, message_type: u8, payload: &[u8], elapsed: Duration) -> String {
        let uses_drive = matches!(message_type, IDENTIFY..=FLUSH | WRITE_TEST_PATTERN | VERIFY_TEST_PATTERN);
        let drive = payload.first().filter(|_| uses_drive).and_then(|&h| self.drives.iter().flatten().find(|d| d.handle == h));
        match drive.filter(|d| d.kind == BLOCK_DRIVE) {
            Some(d) => format!("{}: drive timeout after {} ms\nReset the {}.", d.name, elapsed.as_millis(), self.machine),
            None => stopped(&self.machine),
        }
    }

    /// Sends a request in the session and returns the payload of an OK
    /// response, which is at least `len` bytes. NO_SESSION ends the session.
    fn request(
        &mut self,
        message_type: u8,
        payload: &[u8],
        len: usize,
        target: Option<Target>,
    ) -> io::Result<Vec<u8>> {
        let r = self.respond(message_type, payload)?;
        result(message_type, r, len, target)
    }

    /// Sends a request in the session and returns its response, whatever its
    /// STATUS. NO_SESSION ends the session.
    fn respond(&mut self, message_type: u8, payload: &[u8]) -> io::Result<Response> {
        if !self.session {
            return Err(self.ended_error());
        }
        self.note_map(message_type, payload);
        let r = self.transact(message_type, payload)?;
        if r.status == DRIVE_TIMEOUT {
            // The drive has stopped answering, so it can't read a map.
            self.stale_maps.clear();
        }
        if r.status == NO_SESSION {
            return Err(self.end(format!("Lost connection to the {}. Try again.", self.machine)));
        }
        Ok(r)
    }

    /// Moves the bytes waiting at the port into `rx` without waiting for more.
    /// The Disk Manager ROM can't read while its response is blocked by a full
    /// port buffer, so a request being sent has to keep reading.
    fn take_input(&mut self) -> io::Result<()> {
        let mut buf = [0u8; 4096];
        loop {
            let n = {
                let port = self.port()?;
                if port.bytes_to_read()? == 0 {
                    return Ok(());
                }
                port.set_timeout(Duration::from_millis(1))?;
                match port.read(&mut buf) {
                    Ok(0) => {
                        return Err(io::Error::new(
                            io::ErrorKind::UnexpectedEof,
                            "the port was closed",
                        ));
                    }
                    Ok(n) => n,
                    Err(e)
                        if matches!(
                            e.kind(),
                            io::ErrorKind::TimedOut
                                | io::ErrorKind::WouldBlock
                                | io::ErrorKind::Interrupted
                        ) =>
                    {
                        return Ok(());
                    }
                    Err(e) => return Err(e),
                }
            };
            self.rx.extend_from_slice(&buf[..n]);
        }
    }

    /// Writes a request with a payload of `len` bytes and waits until the
    /// port's output queue is empty, reading whatever arrives meanwhile.
    /// Returns false when that takes longer than T_SEND. Bytes not sent by
    /// then stay queued.
    ///
    /// `tcdrain` and `FlushFileBuffers` wait for an empty queue too, but nothing
    /// could be read meanwhile and they have no timeout. A request longer than One
    /// ROM's channel 1 is sent only once the Disk Manager ROM has read the start of
    /// it.
    fn send(&mut self, frame: &[u8], len: usize) -> io::Result<bool> {
        let deadline = Instant::now() + t_send(len);
        let mut written = 0;
        while written < frame.len() {
            self.take_input()?;
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Ok(false);
            }
            let port = self.port()?;
            // Windows cancels a write at its timeout and still reports every
            // byte written, so a write there has all of T_SEND. Short pieces
            // keep the input being read meanwhile.
            #[cfg(windows)]
            let (timeout, end) = (left, frame.len().min(written + 512));
            #[cfg(not(windows))]
            let (timeout, end) = (left.min(SEND_POLL), frame.len());
            port.set_timeout(timeout)?;
            match port.write(&frame[written..end]) {
                Ok(n) => written += n,
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::TimedOut
                            | io::ErrorKind::WouldBlock
                            | io::ErrorKind::Interrupted
                    ) => {}
                Err(e) => return Err(e),
            }
        }
        while self.port()?.bytes_to_write()? > 0 {
            if Instant::now() >= deadline {
                return Ok(false);
            }
            self.take_input()?;
            thread::sleep(SEND_POLL);
        }
        Ok(true)
    }

    /// Waits for the response with `message_type` and `seq`, handling the
    /// notifications that arrive first. Returns None when the response doesn't
    /// arrive in time or fails its checks.
    fn receive(&mut self, message_type: u8, seq: u16, t_resp: Duration) -> io::Result<Option<Response>> {
        let mut header_deadline = Instant::now() + t_resp;
        loop {
            let now = Instant::now();
            // Whether the start of `rx` is the header of the response, with the
            // rest of the response still to arrive.
            let mut awaiting_rest = false;
            while let Some(start) = self.rx.iter().position(|&b| b == SOF) {
                if start > 0 {
                    self.rx.drain(..start);
                    self.front_deadline = None;
                }
                if self.rx.len() < HEADER_LEN {
                    break;
                }
                let Some(h) = Header::parse(&self.rx) else {
                    self.reject();
                    continue;
                };
                let matching = h.message_type == message_type && h.seq == seq;
                let deadline = *self.front_deadline.get_or_insert(now + t_payload(h.len));
                if self.rx.len() < h.frame_len() {
                    if now < deadline {
                        awaiting_rest = matching;
                        break;
                    }
                    self.discard(h.frame_len());
                    if matching {
                        return Ok(None);
                    }
                    continue;
                }
                if !frame::payload_ok(&h, &self.rx) {
                    self.discard(h.frame_len());
                    if matching {
                        return Ok(None);
                    }
                    continue;
                }
                let f: Vec<u8> = self.rx.drain(..h.frame_len()).collect();
                self.front_deadline = None;
                let payload = f[HEADER_LEN..HEADER_LEN + h.len].to_vec();
                if matching {
                    return Ok(Some(Response {
                        status: h.status,
                        payload,
                    }));
                }
                if h.message_type == NOTIFICATION && self.notified(&payload, h.seq == seq) {
                    header_deadline = Instant::now() + t_resp;
                }
            }
            if !self.rx.contains(&SOF) {
                self.rx.clear();
            }

            let limit = match self.front_deadline {
                Some(d) if awaiting_rest => d,
                Some(d) => d.min(header_deadline),
                None => header_deadline,
            };
            if !awaiting_rest && now >= header_deadline {
                return Ok(None);
            }
            self.read_more(limit.saturating_duration_since(now))?;
        }
    }

    /// Handles a notification. Returns true for PROGRESS for the outstanding
    /// request. A notification of an unknown type is ignored.
    fn notified(&mut self, p: &[u8], outstanding: bool) -> bool {
        match p.first() {
            Some(&NOTIFY_MEDIA_CHANGED) if p.len() >= 8 => {
                self.media_changed.insert(p[4]);
                false
            }
            Some(&NOTIFY_PROGRESS) if p.len() >= 12 => outstanding,
            _ => false,
        }
    }

    /// Rejects the frame at the start of `rx` for its header. Only its SOF is
    /// discarded, so the bytes after it are searched again.
    fn reject(&mut self) {
        self.rx.remove(0);
        self.front_deadline = None;
    }

    /// Rejects the frame of `len` bytes at the start of `rx`, whose header is
    /// correct. Every byte received for it is discarded without being
    /// searched, so a frame inside sector data is never treated as a response.
    fn discard(&mut self, len: usize) {
        self.rx.drain(..len.min(self.rx.len()));
        self.front_deadline = None;
    }

    /// Reads whatever arrives within `timeout`.
    fn read_more(&mut self, timeout: Duration) -> io::Result<()> {
        let port = self.port()?;
        port.set_timeout(timeout.max(Duration::from_millis(1)))?;
        let mut buf = [0u8; 4096];
        match port.read(&mut buf) {
            Ok(0) => Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "the port was closed",
            )),
            Ok(n) => {
                self.rx.extend_from_slice(&buf[..n]);
                Ok(())
            }
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::TimedOut
                        | io::ErrorKind::WouldBlock
                        | io::ErrorKind::Interrupted
                ) =>
            {
                Ok(())
            }
            Err(e) => Err(e),
        }
    }
}

/// The payload of a response with STATUS OK and at least `len` bytes, or the
/// failure its STATUS and payload report.
fn result(message_type: u8, r: Response, len: usize, target: Option<Target>) -> io::Result<Vec<u8>> {
    match r.status {
        OK if r.payload.len() >= len => Ok(r.payload),
        OK => Err(too_short(message_type, r.payload.len(), len)),
        NO_MEDIA => Err(Fault::NoMedia.error()),
        MEDIA_CHANGED => Err(Fault::MediaChanged.error()),
        WRITE_PROTECTED => Err(Fault::WriteProtected.error()),
        s @ 0x20..=0x2F if r.payload.len() >= FAILURE_LEN => {
            let p = &r.payload;
            let word = |at: usize| u16::from_be_bytes([p[at], p[at + 1]]);
            let end = p.len().min(FAILURE_LEN + word(10) as usize);
            let message = cbm_dos::text(&p[FAILURE_LEN..end]);
            match cbm_dos::number(&message) {
                Some(cbm_dos::WRITE_PROTECT_ON) => return Err(Fault::WriteProtected.error()),
                Some(cbm_dos::DRIVE_NOT_READY) => return Err(Fault::NoMedia.error()),
                _ => {}
            }
            if let Some(t) = target.as_ref().filter(|t| matches!(s, DRIVE_TIMEOUT | DRIVE_ABSENT) && t.drive.kind == COMMODORE_DRIVE) {
                let (drive, elapsed_ms) = (t.drive.name.clone(), word(6));
                return Err(Fault::Hung { drive, elapsed_ms, off: s == DRIVE_ABSENT, other: None }.error());
            }
            let done = word(4);
            let write = matches!(message_type, WRITE | WRITE_SET | FORMAT_TRACK);
            let place = target.and_then(|t| t.place(done as u32, &message, message_type));
            Err(Fault::Drive {
                drive: target.map_or("the drive", |t| &t.drive.name).to_string(),
                status: s,
                ata: [p[0], p[1], p[2]],
                done: (message_type == READ).then_some(done),
                elapsed_ms: word(6),
                message,
                place,
                write,
            }
            .error())
        }
        s => Err(rejected(message_type, s)),
    }
}

/// Why the client closes its session, BYE's REASON.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Reason {
    Finished = FINISHED as isize,
    Aborted = ABORTED as isize,
    Error = ERROR as isize,
}

/// The session the client opened, kept open until `bye` closes it.
static OPEN: std::sync::Mutex<Option<Arc<Mutex<Link>>>> = std::sync::Mutex::new(None);

/// Closes the session the client opened, if there is one and it is still open, and
/// the port. `message` is cut to 40 characters and made ASCII.
pub fn bye(reason: Reason, message: &str) {
    let Some(link) = OPEN.lock().unwrap().take() else {
        return;
    };
    let mut link = link.lock().unwrap();
    link.bye(reason, message);
    link.close();
}

/// Sends NOP whenever a session is open and no request has been outstanding
/// for IDLE, until the port fails or the connection is dropped.
fn keepalive(link: Weak<Mutex<Link>>) {
    loop {
        let Some(link) = link.upgrade() else { return };
        let mut l = link.lock().unwrap();
        if l.port.is_none() {
            return;
        }
        let idle = l.idle_since.elapsed();
        if !l.session {
            drop(l);
            drop(link);
            thread::sleep(IDLE);
            continue;
        }
        if idle >= IDLE {
            // The session's end is recorded in `ended`.
            let _ = l.request(NOP, &[], 0, None);
            continue;
        }
        drop(l);
        drop(link);
        thread::sleep(IDLE - idle);
    }
}

/// One ROM's serial port and the sessions on it.
pub struct Connection {
    link: Arc<Mutex<Link>>,
}

/// SUSPEND's request. See PROTOCOL.md for each field.
#[derive(Clone, Debug, PartialEq)]
pub struct Suspend {
    pub cmd_resp: u8,
    pub ram_slot: u8,
    pub offset: u32,
    pub resume_value: Vec<u8>,
    pub reboot_value: Vec<u8>,
    pub restore: Vec<u8>,
}

impl Suspend {
    pub(crate) fn payload(&self) -> io::Result<Vec<u8>> {
        let mut p = vec![self.cmd_resp, self.ram_slot, 0, 0];
        p.extend_from_slice(&self.offset.to_be_bytes());
        for bytes in [&self.resume_value, &self.reboot_value, &self.restore] {
            let len = u16::try_from(bytes.len()).map_err(|_| io::ErrorKind::InvalidInput)?;
            p.extend_from_slice(&len.to_be_bytes());
            p.extend_from_slice(&[0, 0]);
            p.extend_from_slice(bytes);
            p.resize(p.len().next_multiple_of(4), 0);
        }
        if p.len() > MAX_LEN {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        Ok(p)
    }
}

/// Where the Disk Manager ROM is after `Connection::suspend`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Suspended {
    /// In suspend mode, from the SUSPEND response or from a HELLO that got
    /// SUSPENDED or no response.
    Yes,
    /// SUSPEND wasn't executed. The HELLO sent after it opened a session.
    NotExecuted,
}

impl Connection {
    pub fn open(path: &str) -> io::Result<Self> {
        let port = open_port(path).map_err(|e| io::Error::new(e.kind(), format!("{path}: {}", text::os(&e))))?;
        Ok(Self::on(port))
    }

    /// Makes this the connection whose session and port `bye` closes.
    pub fn keep(&self) {
        *OPEN.lock().unwrap() = Some(self.link.clone());
    }

    /// The machine HELLO identified, for example `Amiga`.
    pub fn machine(&self) -> Machine {
        self.link.lock().unwrap().machine.clone()
    }

    /// Uses `port`, with the NOPs that keep a session open.
    pub(crate) fn on(port: Box<dyn SerialPort>) -> Self {
        let link = Arc::new(Mutex::new(Link::new(port)));
        let weak = Arc::downgrade(&link);
        thread::spawn(move || keepalive(weak));
        Self { link }
    }

    /// Sends HELLO, retransmitted every T_RESP_SHORT until a response
    /// arrives.
    pub fn hello(&self) -> io::Result<Hello> {
        Ok(self.link.lock().unwrap().hello(true)?.expect("HELLO waits for a response"))
    }

    /// Opens a session. Fails when the Disk Manager ROM is in suspend mode.
    pub fn session(&self) -> io::Result<()> {
        eprintln!("Connecting to the Disk Manager ROM...");
        match self.hello()? {
            Hello::Opened => Ok(()),
            Hello::Suspended => Err(io::Error::other(
                format!("Failed to connect to the Disk Manager ROM: suspended\nReset the {}.", self.machine()),
            )),
        }
    }

    pub fn close(&self) {
        self.link.lock().unwrap().close();
    }

    /// Closes the session with BYE, unless it has already ended.
    pub fn bye(&self, reason: Reason, message: &str) {
        self.link.lock().unwrap().bye(reason, message);
    }

    /// Opens a session and identifies the drive LIST_DRIVES lists as `name`,
    /// matched regardless of case.
    #[cfg_attr(not(all(test, unix)), allow(dead_code))]
    pub fn drive(&self, name: &str) -> io::Result<PipeBackend> {
        self.session()?;
        self.identify_drive(name, &[])
    }

    /// The drives of a copy, in the open session.
    pub fn pair(&self, from: &str, to: &str, files: Option<[&str; 2]>) -> io::Result<(PipeBackend, Option<PipeBackend>)> {
        if from.eq_ignore_ascii_case(to) {
            return Ok((self.identify_drive(from, files.as_ref().map_or(&[], |f| &f[..]))?, None));
        }
        let path = |n: usize| files.as_ref().map_or(&[][..], |f| &f[n..n + 1]);
        let (drive, id) = self.find_drive(from, path(0))?;
        // Neither drive reads its disk when the second is a unit with two drives.
        let second = match self.find_drive(to, path(1)) {
            Err(e) if e.kind() == io::ErrorKind::InvalidInput => return Err(e),
            second => second,
        };
        let first = self.open_drive(drive, id)?;
        let (drive, id) = second?;
        Ok((first, Some(self.open_drive(drive, id)?)))
    }

    /// Identifies the drive `name` in the open session.
    fn identify_drive(&self, name: &str, files: &[&str]) -> io::Result<PipeBackend> {
        let (drive, id) = self.find_drive(name, files)?;
        self.open_drive(drive, id)
    }

    /// Finds the drive `name` and sends it IDENTIFY. Fails for a unit with two
    /// drives when `name`, or a path in `files`, doesn't have the drive's number.
    fn find_drive(&self, name: &str, files: &[&str]) -> io::Result<(Drive, Identity)> {
        let mut link = self.link.lock().unwrap();
        let not_detected = |link: &mut Link| {
            let name = name.to_ascii_uppercase();
            let detected = detected(link);
            io::Error::new(io::ErrorKind::NotFound, format!("{name}: not detected\nDetected drives: {detected}"))
        };
        let (unit, number) = unit(name);
        let found = link.drives()?.iter().find(|d| d.name.eq_ignore_ascii_case(unit)).cloned();
        let Some(mut drive) = found else { return Err(not_detected(&mut link)) };
        if !matches!(drive.addressing, BY_LBA | BY_TRACK) {
            return Err(io::Error::other(format!(
                "{}: or-dm {CLIENT_VERSION} is too old for this drive. Update or-dm.",
                drive.name
            )));
        }
        let id = identify(&mut link, &drive)?;
        match number {
            _ if id.dual => {
                let whole_unit = |path: &&str| matches!(in_unit(unit, path), Some((None, _)));
                drive.number = number
                    .filter(|_| !files.iter().any(whole_unit))
                    .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, dual_drive(unit)))?;
                drive.name = format!("{unit}:{}", drive.number);
            }
            Some(_) => return Err(not_detected(&mut link)),
            None => {}
        }
        Ok((drive, id))
    }

    /// Opens a drive that has been identified, and has a Commodore drive read its
    /// disk.
    fn open_drive(&self, drive: Drive, id: Identity) -> io::Result<PipeBackend> {
        let mut link = self.link.lock().unwrap();
        if let Some(warning) = link.slow_warning(id.slow_reason) {
            eprintln!("{warning}");
        }
        link.load_modules(Job::Read, &drive, &id.product)?;
        let cylinders = link.identified.get(&drive.handle).copied().unwrap_or(0);
        let mut b = PipeBackend {
            product: id.product,
            jobs: vec![Job::Read],
            link: self.link.clone(),
            drive,
            sectors: id.sectors,
            sector_size: id.sector_size,
            layout: id.layout,
            model: None,
            cylinders,
            volume: id.volume,
            found: None,
            readable: false,
            header: None,
            has_unreported_changes: id.has_unreported_changes,
            seen: Seen::default(),
            ended: link.ended.clone(),
        };
        drop(link);
        let (mut media, mut line) = (id.media, id.line);
        if b.drive.kind == COMMODORE_DRIVE {
            b.model = Model::of(&line);
            if b.model.is_some_and(Model::keeps_map) {
                b.link.lock().unwrap().keep_maps.insert(b.drive.handle);
            }
            media = b.find_disk()?;
            line = b.commodore_line(&line, &media);
            b.found = Some(media.clone());
        }
        if media.present {
            eprintln!("{line}");
        }
        Ok(b)
    }

    /// Sends SUSPEND in the open session. When it gets no response and
    /// CMD_RESP isn't 0x00, sends HELLO to find whether it was executed.
    pub fn suspend(&self, s: &Suspend) -> io::Result<Suspended> {
        let payload = s.payload()?;
        let mut link = self.link.lock().unwrap();
        if !link.session {
            return Err(link.ended_error());
        }
        let Some(r) = link.try_transact(SUSPEND, &payload)? else {
            let reason = stopped(&link.machine);
            let e = link.end(reason);
            if s.cmd_resp == STAY_IN_CMD_RESP {
                return Err(e);
            }
            return Ok(match link.hello(false)? {
                Some(Hello::Opened) => Suspended::NotExecuted,
                Some(Hello::Suspended) | None => Suspended::Yes,
            });
        };
        match r.status {
            OK => {
                link.end("the session was closed".into());
                Ok(Suspended::Yes)
            }
            NO_SESSION => {
                let reason = format!("Lost connection to the {}. Try again.", link.machine);
                Err(link.end(reason))
            }
            s => Err(rejected(SUSPEND, s)),
        }
    }

    /// Sends RESUME, then opens a session with HELLO, which it sends until the
    /// Disk Manager ROM responds. One that starts again takes a few seconds.
    #[cfg_attr(not(all(test, unix)), allow(dead_code))]
    pub fn resume(&self) -> io::Result<()> {
        self.instruction(RESUME)?;
        self.session()
    }

    #[cfg_attr(not(all(test, unix)), allow(dead_code))]
    pub fn reboot(&self) -> io::Result<()> {
        self.instruction(REBOOT)
    }

    #[cfg_attr(not(all(test, unix)), allow(dead_code))]
    fn instruction(&self, message_type: u8) -> io::Result<()> {
        let mut link = self.link.lock().unwrap();
        match link.try_transact(message_type, &[])? {
            Some(r) if r.status == OK => Ok(()),
            Some(r) => Err(rejected(message_type, r.status)),
            None => Err(io::Error::new(
                io::ErrorKind::TimedOut,
                stopped(&link.machine),
            )),
        }
    }
}

impl modules::Rom for Link {
    fn send(&mut self, message_type: u8, payload: &[u8]) -> io::Result<(u8, Vec<u8>)> {
        self.respond(message_type, payload).map(|r| (r.status, r.payload))
    }

    fn started(&mut self) -> io::Result<()> {
        for (handle, cylinders) in self.identified.clone() {
            // A drive that has stopped answering is reported when the job uses it.
            let r = self.respond(IDENTIFY, &[handle, 0, 0, 0])?;
            // A module can access a drive without its DOS.
            let now = if r.status == OK { cylinders_of(&r.payload) } else { None };
            self.identified.insert(handle, now.unwrap_or(cylinders));
        }
        self.capabilities()
    }

    fn max_data(&self) -> usize {
        self.max_data
    }
}

pub struct PipeBackend {
    /// The drive's MODEL, and the jobs that modules have been loaded for.
    product: String,
    jobs: Vec<Job>,
    link: Arc<Mutex<Link>>,
    drive: Drive,
    sectors: u64,
    sector_size: usize,
    /// The layout of the disk in a floppy drive.
    layout: Option<Layout>,
    /// The model of a Commodore drive. None for one that isn't one of the
    /// client's models.
    model: Option<&'static Model>,
    /// The cylinders the Disk Manager ROM accesses without a Commodore drive's DOS,
    /// or 0.
    cylinders: u16,
    /// The volume number of an Apple II disk, or 0.
    volume: u8,
    /// The result of `find_disk` when the drive was opened, until it is used.
    found: Option<Media>,
    /// Whether a Commodore drive could read its disk when `find_disk` last ran.
    readable: bool,
    /// The header of the disk in a Commodore drive whose memory addresses the
    /// client doesn't have.
    header: Option<Vec<u8>>,
    /// Whether the disk can be taken out without a report from the Disk Manager ROM.
    has_unreported_changes: bool,
    seen: Seen,
    ended: Arc<Ended>,
}

/// What `same_disk` compares, from the disk that the client has read.
#[derive(Default)]
struct Seen {
    /// A few sectors and what's in them, in the order that they were read. After a WRITE and a
    /// check the first is one that was written, which isn't on an older copy of the disk.
    sectors: Vec<(u64, Vec<u8>)>,
    /// Those that `compare` had and no check has read again.
    to_compare: Vec<u64>,
    is_written: bool,
    /// The sectors written since the last check. They are on whichever disk is in the drive.
    written: BTreeMap<u64, Vec<u8>>,
    /// The first sector of the track that the last check was for.
    track: Option<u64>,
    /// The byte in a Commodore drive's memory that `cbm_dos::mark` has changed.
    mark: Option<u8>,
}

impl Seen {
    /// Records a sector that was read. An empty one is the same on many disks.
    fn read(&mut self, lba: u64, sector: &[u8]) {
        const ENOUGH: usize = 8;
        let is_empty = sector.iter().all(|b| *b == sector[0]);
        if self.sectors.len() < ENOUGH && !is_empty && self.sectors.iter().all(|s| s.0 != lba) {
            self.sectors.push((lba, sector.to_vec()));
        }
    }

    fn compare(&mut self, lba: u64, sector: &[u8]) {
        if !self.is_written && !self.to_compare.contains(&lba) {
            if self.sectors.iter().all(|s| s.0 != lba) {
                self.sectors.push((lba, sector.to_vec()));
            }
            self.to_compare.push(lba);
        }
    }

    /// The sector to read again.
    fn next(&self) -> Option<(u64, Vec<u8>)> {
        let known = || self.sectors.iter().filter(|s| !self.written.contains_key(&s.0));
        known().find(|s| self.to_compare.contains(&s.0)).or(known().next()).cloned()
    }

    /// Records a WRITE of `data` from `lba`.
    fn wrote(&mut self, lba: u64, data: &[u8], size: usize) {
        self.written.extend((lba..).zip(data.chunks(size).map(<[u8]>::to_vec)));
    }

    /// The disk is still the same one.
    fn passed(&mut self) {
        let written = std::mem::take(&mut self.written);
        if let Some(first) = written.iter().next() {
            self.sectors.retain(|s| !written.contains_key(&s.0));
            self.sectors.insert(0, (*first.0, first.1.clone()));
            self.is_written = true;
        }
    }
}

/// A drive and its media, from IDENTIFY.
struct Identity {
    /// MODEL.
    product: String,
    media: Media,
    has_unreported_changes: bool,
    sectors: u64,
    sector_size: usize,
    layout: Option<Layout>,
    /// The drive as the client displays it. For a Commodore drive, its DOS and
    /// model.
    line: String,
    slow_reason: u8,
    /// Whether the drive's unit has two drives.
    dual: bool,
    /// The number in the headers of an Apple II disk's sectors. 0 when the drive can't
    /// read one.
    volume: u8,
}

impl PipeBackend {
    /// Opens the client's session on the port at `path`, which `bye` closes,
    /// and identifies the drive. `files` are the paths on its disk the command has.
    pub fn open(path: &str, drive: &str, files: &[&str]) -> io::Result<Self> {
        let c = Connection::open(path)?;
        c.keep();
        c.session()?;
        c.identify_drive(drive, files)
    }

    /// Opens the client's session on the port at `path`, which `bye` closes,
    /// for a copy from the drive `from` to the drive `to`. The second is None
    /// when both are one drive. `files` are the path on each drive's disk, for a
    /// command that has them.
    pub fn open_pair(path: &str, from: &str, to: &str, files: Option<[&str; 2]>) -> io::Result<(Self, Option<Self>)> {
        let c = Connection::open(path)?;
        c.keep();
        c.session()?;
        c.pair(from, to, files)
    }

    /// The drive's name in LIST_DRIVES.
    pub fn name(&self) -> &str {
        &self.drive.name
    }

    /// Has a Commodore drive read its disk, and works out the disk's layout from
    /// its header.
    fn find_disk(&mut self) -> io::Result<Media> {
        let mut media = Media {
            present: true,
            write_protected: false,
            unreadable: None,
        };
        let model = self.model;
        self.readable = false;
        self.seen = Seen::default();
        if model.is_some_and(Model::two_sided) {
            cbm_dos::select_sides(self, true)?;
        }
        match cbm_dos::initialise(self) {
            Ok(why) => {
                self.readable = why.is_none();
                media.unreadable = why;
            }
            Err(e) if Fault::of(&e) == Some(Fault::NoMedia) => {
                self.sectors = 0;
                self.layout = None;
                media.present = false;
                return Ok(media);
            }
            Err(e) => return Err(e),
        }
        let layout = match (model, &media.unreadable) {
            // The drive uses only the first side of a disk it can't identify.
            (Some(m), Some(_)) => m.layouts().pop(),
            (Some(m), None) if m.two_sided() => {
                let side = if self.has_second_side()? { 0 } else { 1 };
                m.layouts().into_iter().nth(side)
            }
            // Any other disk it can read has this layout, whatever its header.
            (Some(m), None) => self.other_drives_disk(m)?.or(m.layouts().pop()),
            (None, Some(why)) => {
                let why = Fault::Unreadable(why.clone());
                return Err(Fault::Disk(format!("{}: {why}", self.drive.name)).error());
            }
            (None, None) => self.recognise()?,
        };
        let Some(layout) = layout else {
            return Err(Fault::Disk(format!("{}: unknown disk", self.drive.name)).error());
        };
        self.set_layout(layout);
        if let Some(m) = model {
            media.write_protected = cbm_dos::write_protected(self, m)?;
            if !m.has_memory() && media.unreadable.is_none() {
                // To find out later whether the disk has been changed.
                self.header = self.read_header()?;
            }
        }
        Ok(media)
    }

    /// The layout of a disk that the drive reads and can't write, for example a 2040's
    /// in a 4040. None for any other.
    fn other_drives_disk(&mut self, model: &Model) -> io::Result<Option<Layout>> {
        for layout in model.also_reads() {
            let format = cbm::for_layout(&layout).expect("a Commodore disk");
            let (track, sector) = format.header_address();
            if self.read_address(track, sector)?.is_ok_and(|h| format.recognises(&h)) {
                return Ok(Some(layout));
            }
        }
        Ok(None)
    }

    /// The header of the disk in the drive. None when the drive can't read it.
    fn read_header(&mut self) -> io::Result<Option<Vec<u8>>> {
        let Some(f) = self.layout.as_ref().and_then(cbm::for_layout) else {
            return Ok(None);
        };
        let at = match f.is_hard_disk() {
            true => f.header_in(&self.read_address(0, 0)?.unwrap_or_default()),
            false => f.header_address(),
        };
        Ok(self.read_address(at.0, at.1)?.ok())
    }

    /// The layout of a disk from its header. None for a disk whose header isn't
    /// one the client recognises.
    fn recognise(&mut self) -> io::Result<Option<Layout>> {
        // Formats with the same header address follow each other.
        let mut read = None;
        let mut header = None;
        for f in cbm::serial() {
            let at = f.header_address();
            if read != Some(at) {
                header = self.read_address(at.0, at.1)?.ok();
                read = Some(at);
            }
            if !header.as_ref().is_some_and(|h| f.recognises(h)) {
                continue;
            }
            self.header = header;
            let layout = f.layout();
            if !layout.as_ref().is_some_and(cbm::is_two_sided) || self.has_second_side()? {
                return Ok(layout);
            }
            // A drive that starts in a one-sided mode. One without the command
            // returns an error, which leaves the disk with one side.
            let two = cbm_dos::select_sides(self, true).is_ok() && cbm_dos::initialise(self)?.is_none();
            let second = two && self.has_second_side()?;
            return Ok(if second { layout } else { layout.and_then(|l| drive::one_side(&l)) });
        }
        Ok(None)
    }

    /// Whether the drive can reach the second side of a 5.25 inch disk. A 1571
    /// can when the disk's header is a two-sided disk's.
    fn has_second_side(&mut self) -> io::Result<bool> {
        const FIRST_TRACK: u16 = 36;
        Ok(match self.read_address(FIRST_TRACK, 0)? {
            Err(Fault::Drive { message, .. }) => cbm_dos::number(&message) != Some(cbm_dos::ILLEGAL_SECTOR),
            _ => true,
        })
    }

    /// Reads a sector before the disk's layout is known. The inner result is an
    /// error when the drive couldn't read it.
    fn read_address(&mut self, track: u16, sector: u16) -> io::Result<Result<Vec<u8>, Fault>> {
        let track = Track::new(track, None, sector as u32 + 1, self.sector_size);
        let run = Run {
            first: sector as u32,
            count: 1,
        };
        let range = self.track_range(0, &track, run);
        match self.send_once(READ, &range, self.sector_size, Some((&track, run))) {
            Ok(data) => Ok(Ok(data)),
            Err(e) => match Fault::of(&e) {
                Some(f @ Fault::Drive { .. }) => Ok(Err(f)),
                _ => Err(e),
            },
        }
    }

    /// A Commodore drive and its disk as the client displays them.
    fn commodore_line(&self, dos: &str, media: &Media) -> String {
        let sectors = match &media.unreadable {
            None => format!(", {} sectors", self.sectors),
            Some(_) => String::new(),
        };
        let protected = if media.write_protected { ", write-protected" } else { "" };
        format!("{}: {dos}{sectors}{protected}", self.drive.name)
    }

    /// Sends a request about the drive, or about `sectors` of its disk. A
    /// Commodore drive that fails it because of the disk's DOS version is made
    /// to accept the version, and the request is sent once more.
    fn send(
        &mut self,
        message_type: u8,
        payload: &[u8],
        len: usize,
        sectors: Option<(&Track, Run)>,
    ) -> io::Result<Vec<u8>> {
        let r = self.send_once(message_type, payload, len, sectors);
        match r {
            Err(e) if dos_mismatch(&e) && self.model.is_some_and(Model::has_memory) => {
                self.same_disk()?;
                self.accept_version()?;
                self.send_once(message_type, payload, len, sectors)
            }
            r => r,
        }
    }

    fn send_once(
        &self,
        message_type: u8,
        payload: &[u8],
        len: usize,
        sectors: Option<(&Track, Run)>,
    ) -> io::Result<Vec<u8>> {
        let target = Target {
            drive: &self.drive,
            sectors,
        };
        self.link.lock().unwrap().request(message_type, payload, len, Some(target))
    }

    /// The requests for `count` sectors from `lba`, as each one's sector range
    /// and where its data are in the caller's buffer. A floppy disk's requests
    /// are each on one track.
    fn requests(&self, lba: u64, count: usize, access: Access) -> Vec<Request> {
        let Some(layout) = &self.layout else {
            return vec![Request {
                range: range(self.drive.handle, 0, self.sector_size, count as u32, lba.to_be_bytes()),
                sectors: None,
                bytes: 0..count * self.sector_size,
            }];
        };
        layout
            .spans(lba, count as u64)
            .flat_map(|(track, span)| {
                self.requests_for(track, span, access).into_iter().map(move |run| {
                    let at = (track.first + run.first as u64 - lba) as usize * track.sector_size;
                    Request {
                        range: self.track_range(0, track, run),
                        sectors: Some((track.clone(), run)),
                        bytes: at..at + run.count as usize * track.sector_size,
                    }
                })
            })
            .collect()
    }

    /// The sector range of `run`, with `x` at offset 1.
    fn track_range(&self, x: u8, track: &Track, run: Run) -> [u8; 16] {
        range(self.drive.handle, x, track.sector_size, run.count, address(self.drive.number, track, run.first))
    }

    /// The request of WRITE_TEST_PATTERN and VERIFY_TEST_PATTERN. A drive that
    /// writes one sector's data to an entire track has only RANDOM_SECTOR.
    fn pattern_request(&self, track: &Track, pattern: Pattern) -> io::Result<Vec<u8>> {
        let generator = [RANDOM, RANDOM_SECTOR]
            .into_iter()
            .find(|&g| bit(&self.drive.generators, g as usize))
            .ok_or_else(|| protocol_error(format!("{} has no test pattern", self.drive.name)))?;
        let mut p = self.track_range(generator, track, track.all()).to_vec();
        p.extend_from_slice(&8u16.to_be_bytes());
        p.extend_from_slice(&[0, 0]);
        p.extend_from_slice(&pattern.seed.to_be_bytes());
        p.extend_from_slice(&pattern.mask.to_be_bytes());
        Ok(p)
    }

    /// Whether the Disk Manager ROM uses its own code for a track. The code takes the
    /// sector that passes the head next. The ROM sends it to the drive only for 4 sectors
    /// or as many as it has room for. It can read a 1571's second side and not write
    /// it.
    fn has_own_code(&self, track: &Track, access: Access) -> bool {
        let side = matches!(access, Access::Read) || track.number <= self.cylinders;
        self.drive.has_own_code(self.cylinders) && side
    }

    /// `run` in the parts that a drive reads or writes at once, if a request doesn't have a whole track.
    fn by_side(&self, track: &Track, run: Run, max: u32) -> Vec<Run> {
        let side = modules::side(&self.product).filter(|_| max < track.sectors);
        side.map_or_else(|| vec![run], |side| split(run, side))
    }

    fn is_disk_ii(&self) -> bool {
        self.layout.as_ref().is_some_and(|l| [apple::SIXTEEN, apple::THIRTEEN].contains(&l.kind))
    }

    /// READ with TRIES `tries`, or READ_SET for more sectors of a track than fit in a request.
    fn read_with(&mut self, lba: u64, buf: &mut [u8], tries: u8) -> io::Result<()> {
        let count = buf.len() / self.sector_size;
        if tries != ONE_TRY
            && count > self.max_sectors() as usize
            && let Some(layout) = self.layout.clone()
            && let [(track, run)] = layout.spans(lba, count as u64).collect::<Vec<_>>()[..]
        {
            let sectors: Vec<u32> = (run.first..run.first + run.count).collect();
            if let Some(sets) = self.sets_for(track, &sectors, Access::Read)? {
                for set in sets {
                    let data = self.read_set(track, &set)?;
                    for (&s, data) in set.iter().zip(data.chunks(self.sector_size)) {
                        buf[(s - run.first) as usize * self.sector_size..][..self.sector_size].copy_from_slice(data);
                    }
                }
                self.seen.read(lba, &buf[..self.sector_size]);
                return Ok(());
            }
        }
        for mut r in self.requests(lba, buf.len() / self.sector_size, Access::Read) {
            r.range[1] = tries;
            let sectors = r.sectors.as_ref().map(|(t, run)| (t, *run));
            let data = self.send(READ, &r.range, r.bytes.len(), sectors)?;
            let to = &mut buf[r.bytes];
            match r.sectors.as_ref().and_then(|(t, run)| in_turn(t, *run)) {
                Some(sectors) => {
                    for (sector, n) in to.chunks_mut(self.sector_size).zip(sectors) {
                        sector.copy_from_slice(&data[n * self.sector_size..][..self.sector_size]);
                    }
                }
                None => to.copy_from_slice(&data[..to.len()]),
            }
        }
        self.seen.read(lba, &buf[..self.sector_size]);
        Ok(())
    }

    /// Writes `buf` to consecutive sectors, without a FLUSH.
    /// Loads what `job` uses, before its first request. CYLINDERS can change.
    fn prepare(&mut self, job: Job) -> io::Result<()> {
        if self.jobs.contains(&job) {
            return Ok(());
        }
        let mut link = self.link.lock().unwrap();
        link.load_modules(job, &self.drive, &self.product)?;
        self.cylinders = link.identified.get(&self.drive.handle).copied().unwrap_or(self.cylinders);
        self.jobs.push(job);
        Ok(())
    }

    fn write_run(&mut self, lba: u64, buf: &[u8]) -> io::Result<()> {
        for r in self.requests(lba, buf.len() / self.sector_size, Access::Write) {
            let sectors = r.sectors.as_ref().map(|(t, run)| (t, *run));
            let mut payload = [&r.range[..], &buf[r.bytes]].concat();
            if let Some(sectors) = r.sectors.as_ref().and_then(|(t, run)| in_turn(t, *run)) {
                let (_, to) = payload.split_at_mut(r.range.len());
                let from = to.to_vec();
                for (sector, n) in from.chunks(self.sector_size).zip(sectors) {
                    to[n * self.sector_size..][..self.sector_size].copy_from_slice(sector);
                }
            }
            self.send(WRITE, &payload, 0, sectors)?;
        }
        Ok(())
    }

    /// The same, after a check of the disk. It finds whether a WRITE failed because the disk was
    /// changed.
    fn write_checked(&mut self, lba: u64, buf: &[u8]) -> io::Result<()> {
        if let Err(e) = self.write_run(lba, buf) {
            let e = self.or_changed(e);
            // Any of the sectors can have been written.
            self.seen = Seen::default();
            return Err(e);
        }
        if self.has_unreported_changes {
            self.seen.wrote(lba, buf, self.sector_size);
        }
        Ok(())
    }

    /// The same for the sectors `set` of a track.
    fn write_set_checked(&mut self, track: &Track, set: &[u32], data: &[u8]) -> io::Result<()> {
        let (Some(&first), Some(&last)) = (set.first(), set.last()) else { return Ok(()) };
        if first == last {
            return self.write_checked(track.first + first as u64, data);
        }
        let run = Run { first, count: last - first + 1 };
        let payload = [&self.track_range(0, track, run)[..], data, &bits_of(set, run)].concat();
        if let Err(e) = self.send(WRITE_SET, &payload, 0, Some((track, run))) {
            let e = self.or_changed(e);
            self.seen = Seen::default();
            return Err(e);
        }
        if self.has_unreported_changes {
            for (&s, data) in set.iter().zip(data.chunks(self.sector_size)) {
                self.seen.wrote(track.first + s as u64, data, self.sector_size);
            }
        }
        Ok(())
    }

    /// Checks the disk before a WRITE to the track that starts at `track`, if the last WRITE was
    /// to another one.
    fn check_before(&mut self, track: u64) -> io::Result<()> {
        if self.seen.track != Some(track) {
            self.check()?;
            self.seen.track = Some(track);
        }
        Ok(())
    }

    /// Fails with `Fault::MediaChanged` if the disk isn't the one the client has read. There's
    /// no check of a drive that the Disk Manager ROM has its own code for, because the ROM would
    /// have to send the code to the drive again after each one.
    fn check(&mut self) -> io::Result<()> {
        if !self.has_unreported_changes || self.drive.has_own_code(self.cylinders) {
            return Ok(());
        }
        self.same_disk()?;
        if let Some(m) = self.model.filter(|m| m.records_changes())
            && self.seen.mark.is_none()
        {
            self.seen.mark = Some(cbm_dos::mark(self, m)?);
        }
        self.seen.passed();
        Ok(())
    }

    /// The same for any drive whose changes the Disk Manager ROM doesn't report.
    ///
    /// A Commodore drive's record of a change is cleared when its DOS reads the new disk, which
    /// it does by itself. That also removes the mark. Without a mark a sector is read again.
    fn same_disk(&mut self) -> io::Result<()> {
        if !self.has_unreported_changes {
            return Ok(());
        }
        if let Some(m) = self.model.filter(|m| m.records_changes()) {
            let is_changed = cbm_dos::disk_changed(self, m)? == Some(true);
            if is_changed || (self.seen.mark.is_some() && !cbm_dos::is_marked(self, m)?) {
                return Err(Fault::MediaChanged.error());
            }
        }
        if self.seen.mark.is_some() { Ok(()) } else { self.read_again() }
    }

    /// Reads a sector that the client has read or written before, and compares it.
    fn read_again(&mut self) -> io::Result<()> {
        let Some((lba, data)) = self.seen.next() else { return Ok(()) };
        self.seen.to_compare.retain(|&n| n != lba);
        let mut now = vec![0; data.len()];
        match self.read_with(lba, &mut now, 0) {
            Ok(()) if now == data => Ok(()),
            Ok(()) => Err(Fault::MediaChanged.error()),
            Err(e) => Err(match Fault::of(&e) {
                // The disk is out, or another one is in.
                Some(Fault::Drive { message, .. })
                    if matches!(cbm_dos::number(&message), Some(cbm_dos::NO_SYNC | cbm_dos::ID_MISMATCH)) =>
                {
                    Fault::MediaChanged.error()
                }
                _ => e,
            }),
        }
    }

    /// The error of a WRITE that failed, or `Fault::MediaChanged` if the disk was changed.
    fn or_changed(&mut self, e: io::Error) -> io::Error {
        let of_disk = match Fault::of(&e) {
            Some(Fault::Drive { status, .. }) => matches!(status, DRIVE_ERROR | TRACK_ERROR),
            Some(Fault::NoMedia | Fault::WriteProtected) => true,
            _ => false,
        };
        match of_disk.then(|| self.same_disk()) {
            Some(Err(changed)) if Fault::of(&changed) == Some(Fault::MediaChanged) => changed,
            _ => e,
        }
    }

    /// Sends FLUSH to a drive that has it.
    fn flush(&mut self) -> io::Result<()> {
        if self.drive.supports(FLUSH) {
            self.send(FLUSH, &[self.drive.handle, 0, 0, 0], 0, None)?;
        }
        if self.drive.has_own_code(self.cylinders) {
            return Ok(());
        }
        self.write_side()
    }

    /// Has a drive write the side of a track that its DOS keeps in memory. It does so by itself only once the bus
    /// has been quiet for a while, and a reset of the drive loses it.
    fn write_side(&mut self) -> io::Result<()> {
        // Job 7's place in the DOS's job queue, and the job that writes the side.
        const JOB: [u8; 3] = [0x09, 0, 1];
        const WRITE_SIDE: u8 = 0xA2;
        const LIMIT: Duration = Duration::from_secs(20);
        if modules::side(&self.product).is_none() {
            return Ok(());
        }
        self.drive_command(&[b"M-W", &JOB[..], &[WRITE_SIDE]].concat(), LIMIT)?;
        let mut result = WRITE_SIDE;
        for _ in 0..100 {
            let reply = self.drive_command(&[b"M-R", &JOB[..]].concat(), LIMIT)?;
            // A 0 can be left out before the carriage return.
            result = if reply.len() > 1 { reply[0] } else { 0 };
            if result < 0x80 {
                break;
            }
        }
        match result {
            0 | 1 => Ok(()),
            8 => Err(io::Error::other(format!("{}: write failed: 26,WRITE PROTECT ON", self.drive.name))),
            _ => Err(io::Error::other(format!("{}: write failed: 25,WRITE ERROR", self.drive.name))),
        }
    }
}

/// A READ or a WRITE.
struct Request {
    range: [u8; 16],
    sectors: Option<(Track, Run)>,
    /// Its data in the caller's buffer.
    bytes: std::ops::Range<usize>,
}

/// A sector range, with `x` at the offset each command defines.
fn range(handle: u8, x: u8, sector_size: usize, count: u32, address: [u8; 8]) -> [u8; 16] {
    let mut p = [0u8; 16];
    p[0] = handle;
    p[1] = x;
    p[2..4].copy_from_slice(&(sector_size as u16).to_be_bytes());
    p[4..8].copy_from_slice(&count.to_be_bytes());
    p[8..].copy_from_slice(&address);
    p
}

/// The address of the sector `n` from the start of a track, in the drive with this
/// number in its unit.
fn address(drive: u8, track: &Track, n: u32) -> [u8; 8] {
    let mut a = [0u8; 8];
    a[..2].copy_from_slice(&track.number.to_be_bytes());
    a[2] = track.side.unwrap_or(0);
    a[3] = drive;
    a[4..6].copy_from_slice(&track.header(n).to_be_bytes());
    a
}

/// Where each sector of `run` is in a request, for a track the drive has in another order.
/// None for a request in the image's order, which one sector's always is.
fn in_turn(track: &Track, run: Run) -> Option<impl Iterator<Item = usize>> {
    let track = track.clone();
    (track.headers.is_some() && run.count > 1).then(|| (run.first..run.first + run.count).map(move |n| track.header(n) as usize))
}

/// CYLINDERS in IDENTIFY's response.
fn cylinders_of(id: &[u8]) -> Option<u16> {
    Some(u16::from_be_bytes(id.get(16..18)?.try_into().unwrap()))
}

fn identify(link: &mut Link, drive: &Drive) -> io::Result<Identity> {
    let target = || Some(Target { drive, sectors: None });
    let ask = |link: &mut Link| link.request(IDENTIFY, &[drive.handle, 0, 0, 0], 88, target());
    let mut id = ask(link)?;
    if drive.kind == FLOPPY_DRIVE && link.machine.disks() == Some(Disks::Apple) && id.get(88) == Some(&0) {
        // The ROM detects the kind of disk from the track under the head, which can be one that
        // isn't formatted. Track 0 is formatted on every disk that a machine starts from.
        let size = u16::from_be_bytes([id[2], id[3]]) as usize;
        let first = range(drive.handle, 1, size, 1, [0; 8]);
        match link.request(READ, &first, size, target()).map_err(|e| (Fault::of(&e), e)) {
            Err((Some(Fault::Drive { .. }), _)) | Ok(_) => id = ask(link)?,
            Err((_, e)) => return Err(e),
        }
    }
    let (flags, detects, slow_reason) = (id[1], id[4], id[6]);
    let dual = id[7] == 2;
    let volume = id.get(88).copied().unwrap_or(0);
    let sector_size = u16::from_be_bytes([id[2], id[3]]) as usize;
    let capacity = u64::from_be_bytes(id[8..16].try_into().unwrap());
    let text = |r: std::ops::Range<usize>| String::from_utf8_lossy(&id[r]).trim().to_string();
    let fail = |what: String| Err(Fault::Disk(format!("{}: {what}", drive.name)).error());
    link.identified.insert(drive.handle, cylinders_of(&id).unwrap_or(0));
    let product = text(20..60);
    let has_unreported_changes = flags & REMOVABLE != 0 && detects & CHANGES == 0;
    let media = Media {
        present: detects & PRESENT == 0 || flags & PRESENT != 0,
        write_protected: flags & PROTECTED != 0,
        unreadable: None,
    };
    let protected = if media.write_protected { ", write-protected" } else { "" };
    if sector_size == 0 {
        return fail("0-byte sectors aren't supported".into());
    }
    if link.max_data < sector_size {
        return fail("a transfer size of 0 sectors isn't supported".into());
    }
    if !media.present {
        if !drive.floppy() {
            return fail("no disk".into());
        }
        return Ok(Identity {
            product: product.clone(),
            media,
            has_unreported_changes,
            sectors: 0,
            sector_size,
            layout: None,
            line: String::new(),
            slow_reason,
            dual,
            volume,
        });
    }
    if drive.kind == COMMODORE_DRIVE {
        // Its disk is found with commands to its DOS.
        return Ok(Identity {
            product: product.clone(),
            media,
            has_unreported_changes,
            sectors: 0,
            sector_size,
            layout: None,
            line: cbm_dos::model(&text(20..60)).to_string(),
            slow_reason,
            dual,
            volume,
        });
    }
    if drive.floppy() {
        let Some(layout) = layout::of_drive(link.machine.disks(), id[5], id[19]) else {
            return fail("unknown disk".into());
        };
        let sectors = layout.sectors();
        return Ok(Identity {
            product: product.clone(),
            media,
            has_unreported_changes,
            sectors,
            sector_size: layout.sector_size().unwrap_or(sector_size),
            layout: Some(layout),
            // An Amiga's MODEL starts with the drive's name.
            line: match link.machine.disks() == Some(Disks::Apple) {
                true => format!("{}: {}, {sectors} sectors{protected}", drive.name, text(20..60)),
                false => format!("{}, {sectors} sectors{protected}", text(20..60)),
            },
            slow_reason,
            dual,
            volume,
        });
    }
    if sector_size != HARD_DISK_SECTOR {
        return fail(format!("{sector_size}-byte sectors aren't supported"));
    }
    if capacity == 0 {
        return fail("disk unreadable".into());
    }
    Ok(Identity {
            product,
        media,
        has_unreported_changes,
        sectors: capacity,
        sector_size,
        layout: None,
        line: match drive.kind {
            BLOCK_DRIVE => format!("{}: {}, {capacity} sectors{protected}", drive.name, text(20..60)),
            _ => format!(
                "{}: {}, serial {}, firmware {}, {capacity} sectors{protected}",
                drive.name,
                text(20..60),
                text(60..80),
                text(80..88),
            ),
        },
        slow_reason,
        dual,
        volume,
    })
}

/// `run` in parts that don't go over a multiple of `size`.
fn split(run: Run, size: u32) -> Vec<Run> {
    let end = run.first + run.count;
    (run.first / size..end.div_ceil(size))
        .map(|n| (run.first.max(n * size), end.min((n + 1) * size)))
        .map(|(first, end)| Run { first, count: end - first })
        .collect()
}

impl Backend for PipeBackend {
    fn source(&self) -> String {
        self.drive.name.clone()
    }

    fn sector_size(&self) -> usize {
        self.sector_size
    }

    fn sector_count(&self) -> u64 {
        self.sectors
    }

    fn max_sectors(&self) -> u32 {
        // A module for another drive can have changed it.
        let max = (self.link.lock().unwrap().max_data / self.sector_size) as u32;
        self.layout.as_ref().map_or(max, |l| max.min(l.longest_track()))
    }

    fn read(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()> {
        self.read_with(lba, buf, 0)
    }

    fn read_once(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()> {
        self.read_with(lba, buf, ONE_TRY)
    }

    fn write(&mut self, lba: u64, buf: &[u8]) -> io::Result<()> {
        self.prepare(Job::Write)?;
        self.seen = Seen::default();
        self.write_run(lba, buf)?;
        self.flush()
    }

    fn write_sectors(&mut self, sectors: &BTreeMap<u64, &[u8]>) -> io::Result<()> {
        self.prepare(Job::Write)?;
        let Some(layout) = self.layout.clone() else {
            return write_runs(self.max_sectors(), sectors, |lba, data| {
                self.check()?;
                self.write_checked(lba, data)?;
                self.flush()
            });
        };
        for track in layout.tracks() {
            let on_track = sectors.range(track.first..track.first + track.sectors as u64);
            let wanted: Vec<u32> = on_track.map(|(n, _)| (n - track.first) as u32).collect();
            if wanted.is_empty() {
                continue;
            }
            self.check_before(track.first)?;
            if let Some(sets) = self.sets_for(track, &wanted, Access::Write)? {
                for set in sets {
                    let data: Vec<&[u8]> = set.iter().map(|&s| sectors[&(track.first + s as u64)]).collect();
                    self.write_set_checked(track, &set, &data.concat())?;
                }
                continue;
            }
            let own_code = self.has_own_code(track, Access::Write);
            let max = self.max_sectors();
            let sides = self.by_side(track, track.all(), max);
            let on_side = |r: &Run| wanted.iter().copied().filter(|s| (r.first..r.first + r.count).contains(s)).collect::<Vec<_>>();
            for run in sides.iter().flat_map(|r| track.requests_of(&on_side(r), max, Access::Write, own_code)) {
                let first = track.first + run.first as u64;
                let data: Vec<&[u8]> = (first..first + run.count as u64).map(|n| sectors[&n]).collect();
                self.write_checked(first, &data.concat())?;
            }
        }
        self.flush()
    }

    fn compare(&mut self, lba: u64, data: &[u8]) {
        self.seen.compare(lba, data);
    }

    fn check_disk(&mut self) -> io::Result<()> {
        if self.seen.written.is_empty() {
            return Ok(());
        }
        self.check()?;
        self.seen.track = None;
        match (self.model, self.seen.mark.take()) {
            (Some(m), Some(was)) => cbm_dos::set_free_count(self, m, was),
            _ => Ok(()),
        }
    }

    fn ended(&self) -> Arc<Ended> {
        self.ended.clone()
    }

    fn floppy(&self) -> Option<&str> {
        self.drive.floppy().then_some(self.drive.name.as_str())
    }

    fn media(&mut self) -> io::Result<Media> {
        if !self.drive.floppy() {
            return Ok(Media {
                present: true,
                write_protected: false,
                unreadable: None,
            });
        }
        if self.drive.kind == COMMODORE_DRIVE {
            return match self.found.take() {
                Some(media) => Ok(media),
                None => self.find_disk(),
            };
        }
        let id = identify(&mut self.link.lock().unwrap(), &self.drive)?;
        self.sectors = id.sectors;
        self.layout = id.layout;
        self.volume = id.volume;
        self.seen = Seen::default();
        Ok(id.media)
    }

    fn take_media_changed(&mut self) -> bool {
        self.link.lock().unwrap().media_changed.remove(&self.drive.handle)
    }

    fn disk_changed(&mut self) -> io::Result<bool> {
        if self.drive.kind != COMMODORE_DRIVE {
            return Ok(false);
        }
        if let Some(m) = self.model
            && self.readable
            && m.has_memory()
            && let Some(changed) = cbm_dos::disk_changed(self, m)?
        {
            return Ok(changed);
        }
        let readable = match cbm_dos::initialise(self) {
            Ok(why) => why.is_none(),
            Err(e) if Fault::of(&e) == Some(Fault::NoMedia) => false,
            Err(e) => return Err(e),
        };
        if !readable || !self.readable {
            return Ok(readable != self.readable);
        }
        // A drive whose memory addresses the client doesn't have.
        let new = self.read_header()?;
        Ok(new.is_none() || new != self.header)
    }

    fn layout(&self) -> Option<Layout> {
        self.layout.clone()
    }

    fn layouts(&self) -> Vec<Layout> {
        match self.model {
            Some(m) => m.layouts(),
            None if self.is_disk_ii() => vec![apple::sixteen(), apple::thirteen()],
            None => self.layout.clone().into_iter().collect(),
        }
    }

    fn track_of(&self, lba: u64) -> Option<std::ops::Range<u64>> {
        let layout = self.layout.as_ref()?;
        // Only a few of the directory's sectors are used at a time, which is quicker one by one.
        // A two-sided disk also has part of the map on the same track of the second side.
        let directory = cbm::for_layout(layout).map_or(0, |f| f.header_address().0);
        let is_directory = |t: &Track| t.number == directory || t.number == directory + commodore::SIDE;
        // With less memory the Disk Manager ROM reads one sector at a time from a Disk II.
        let at_once = |t: &Track| match t.headers {
            Some(_) => self.max_sectors() >= t.sectors,
            None => self.has_own_code(t, Access::Read) && !is_directory(t),
        };
        let (track, _) = layout.spans(lba, 1).next().filter(|(t, _)| at_once(t))?;
        Some(track.first..track.first + track.sectors as u64)
    }

    fn requests_for(&self, track: &Track, run: Run, access: Access) -> Vec<Run> {
        let (max, own_code) = (self.max_sectors(), self.has_own_code(track, access));
        self.by_side(track, run, max).into_iter().flat_map(|run| track.requests(run, max, access, own_code)).collect()
    }

    fn sets_for(&mut self, track: &Track, sectors: &[u32], access: Access) -> io::Result<Option<Vec<Vec<u32>>>> {
        self.prepare(if matches!(access, Access::Read) { Job::Read } else { Job::Write })?;
        let max = self.max_sectors();
        let has_sets = [READ_SET, WRITE_SET].iter().all(|&c| self.drive.supports(c)) && self.has_own_code(track, Access::Write);
        if !has_sets || max < 2 || max >= track.sectors {
            return Ok(None);
        }
        let system = self.link.lock().unwrap().machine.modules();
        let spacings = system.and_then(|s| modules::spacings(s, &self.product));
        Ok(spacings.map(|s| track.sets_of(sectors, max, if matches!(access, Access::Read) { s.read } else { s.write })))
    }

    fn read_set(&mut self, track: &Track, set: &[u32]) -> io::Result<Vec<u8>> {
        let (Some(&first), Some(&last)) = (set.first(), set.last()) else { return Ok(Vec::new()) };
        let run = Run { first, count: last - first + 1 };
        let len = set.len() * self.sector_size;
        if run.count == 1 {
            return self.send(READ, &self.track_range(0, track, run), len, Some((track, run)));
        }
        let payload = [&self.track_range(0, track, run)[..], &bits_of(set, run)].concat();
        self.send(READ_SET, &payload, len, Some((track, run)))
    }

    fn write_set(&mut self, track: &Track, set: &[u32], data: &[u8]) -> io::Result<()> {
        self.prepare(Job::Write)?;
        self.seen = Seen::default();
        self.write_set_checked(track, set, data)?;
        self.flush()
    }

    fn model(&self) -> Option<&'static Model> {
        self.model
    }

    fn detects_protection(&self) -> bool {
        self.model.is_some_and(Model::has_memory)
    }

    fn format_limit(&self) -> Duration {
        self.model.map_or(cbm_dos::FORMAT_LIMIT, Model::format_limit)
    }

    // In a two-sided drive track 36 is the second side's first.
    fn forty_tracks(&self) -> Option<Layout> {
        let l = self.model?.larger.first()?();
        (self.cylinders as usize >= l.tracks().len()).then_some(l)
    }

    fn sector_id(&mut self) -> io::Result<[u8; 2]> {
        if self.drive.kind == FLOPPY_DRIVE {
            return Ok([0, self.volume]);
        }
        let model = self.model;
        cbm_dos::sector_id(self, model)
    }

    fn set_layout(&mut self, layout: Layout) {
        // The tracks of the other kind of disk have to be formatted, as if there were none.
        if self.is_disk_ii() && self.layout.as_ref().is_some_and(|l| l.kind != layout.kind) {
            self.volume = 0;
        }
        self.sectors = layout.sectors();
        self.layout = Some(layout);
    }

    fn accept_version(&mut self) -> io::Result<()> {
        match self.model {
            Some(m) => cbm_dos::accept_version(self, m),
            None => Err(io::ErrorKind::Unsupported.into()),
        }
    }

    fn supports(&self, message_type: u8) -> bool {
        self.drive.supports(message_type)
    }

    fn machine(&self) -> Option<Machine> {
        Some(self.link.lock().unwrap().machine.clone())
    }

    fn drive(&self) -> Option<&Drive> {
        Some(&self.drive)
    }

    fn write_pattern(&mut self, track: &Track, pattern: Pattern) -> io::Result<Written> {
        self.prepare(Job::Test)?;
        let req = self.pattern_request(track, pattern)?;
        let b = bitmap_len(track.sectors);
        let r = self.send(WRITE_TEST_PATTERN, &req, 4 + b, None)?;
        Ok(Written {
            unwritten: set_sectors(&r[4..], track),
            retries: retries(&r),
        })
    }

    fn verify_pattern(&mut self, track: &Track, pattern: Pattern) -> io::Result<Verified> {
        self.prepare(Job::Test)?;
        let req = self.pattern_request(track, pattern)?;
        let b = bitmap_len(track.sectors);
        let r = self.send(VERIFY_TEST_PATTERN, &req, 4 + 2 * b, None)?;
        Ok(Verified {
            unreadable: set_sectors(&r[4..], track),
            differs: set_sectors(&r[4 + b..], track),
            retries: retries(&r),
        })
    }

    fn format_track(&mut self, track: &Track, id: [u8; 2]) -> io::Result<()> {
        self.prepare(Job::Format)?;
        let req = [&self.track_range(0, track, track.all())[..], &id, &[0; 2]].concat();
        self.send(FORMAT_TRACK, &req, 4, Some((track, track.all()))).map(|_| ())
    }

    fn copy_track(&mut self, track: &Track, to: &Drive) -> Result<Copied, CopyError> {
        self.prepare(Job::Copy).map_err(|error| CopyError { destination: false, error })?;
        let mut req = self.track_range(to.handle, track, track.all()).to_vec();
        req.extend_from_slice(&address(to.number, track, 0));
        let b = bitmap_len(track.sectors);
        let mut link = self.link.lock().unwrap();
        let source = |error: io::Error| CopyError {
            destination: false,
            error,
        };
        let r = link.respond(COPY_TRACK, &req).map_err(source)?;
        // FAILED, in the payload of a failure of one of the drives.
        let destination = match r.status {
            0x10..=0x1F => r.payload.first() == Some(&1),
            0x20..=0x2F => r.payload.get(3) == Some(&1),
            _ => false,
        };
        let drive = if destination { to } else { &self.drive };
        let target = Target { drive, sectors: None };
        let r = result(COPY_TRACK, r, 4 + 2 * b, Some(target)).map_err(|error| CopyError { destination, error })?;
        Ok(Copied {
            unreadable: set_sectors(&r[4..], track),
            unwritten: set_sectors(&r[4 + b..], track),
        })
    }

    fn drive_command(&mut self, command: &[u8], timeout: Duration) -> io::Result<Vec<u8>> {
        let p = command_payload(self.drive.handle, command, timeout);
        let r = self.send_once(DRIVE_COMMAND, &p, 4, None)?;
        let len = u16::from_be_bytes([r[0], r[1]]) as usize;
        let Some(reply) = r.get(4..4 + len).map(<[u8]>::to_vec) else {
            return Err(too_short(DRIVE_COMMAND, r.len(), 4 + len));
        };
        // Format, scratch, validate, rename and copy.
        if matches!(command.first(), Some(b'N' | b'S' | b'V' | b'R' | b'C')) {
            self.write_side()?;
        }
        Ok(reply)
    }
}

/// The payload of DRIVE_COMMAND.
fn command_payload(handle: u8, command: &[u8], timeout: Duration) -> Vec<u8> {
    let mut p = vec![handle, 0];
    p.extend_from_slice(&(timeout.as_secs() as u16).to_be_bytes());
    p.extend_from_slice(&(command.len() as u16).to_be_bytes());
    p.extend_from_slice(&[0, 0]);
    p.extend_from_slice(command);
    p.resize(p.len().next_multiple_of(4), 0);
    p
}

/// B, the length of a bitmap with a bit for each of `count` sectors.
fn bitmap_len(count: u32) -> usize {
    (count as usize).div_ceil(8).next_multiple_of(4)
}

/// The sectors of a track whose bits are set in the bitmap at the start of
/// `p`, numbered as on the disk.
fn set_sectors(p: &[u8], track: &Track) -> Vec<u32> {
    (0..track.sectors)
        .filter(|&n| bit(p, (track.header(n) - track.first_sector) as usize))
        .map(|n| track.first_sector as u32 + n)
        .collect()
}

/// RETRIES in the response to a command on a track.
fn retries(r: &[u8]) -> u32 {
    u16::from_be_bytes([r[2], r[3]]) as u32
}

#[cfg(test)]
mod format_tests {
    use super::*;

    #[test]
    fn drive_entries_are_parsed_by_length() {
        let entry = |handle: u8, kind: u8, name: &str, length: u16| {
            let mut e = vec![0u8; length as usize];
            e[0..2].copy_from_slice(&length.to_be_bytes());
            e[2] = handle;
            e[3] = kind;
            e[4] = if kind == FLOPPY_DRIVE { BY_TRACK } else { BY_LBA };
            if e.len() >= 72 {
                e[8..24].fill(b' ');
                e[8..8 + name.len()].copy_from_slice(name.as_bytes());
                e[24 + READ as usize / 8] = 1 << (READ % 8);
                e[40] = 0x02;
            }
            e
        };
        let mut p = entry(0, ATA_DISK, "HD0", 72);
        p.extend(entry(3, 0x7E, "XY0", 80));
        p.extend(entry(4, FLOPPY_DRIVE, "DF1", 72));
        let d = parse_drives(&p).unwrap();
        let names: Vec<(u8, u8, &str)> = d.iter().map(|d| (d.handle, d.kind, d.name.as_str())).collect();
        assert_eq!(names, [(0, ATA_DISK, "HD0"), (3, 0x7E, "XY0"), (4, FLOPPY_DRIVE, "DF1")]);
        assert!(bit(&d[2].generators, RANDOM as usize));
        assert!(d[2].supports(READ) && !d[2].supports(WRITE));
        assert!(d[2].floppy() && !d[1].floppy());
        assert!(parse_drives(&[]).unwrap().is_empty());
        assert!(parse_drives(&entry(0, ATA_DISK, "HD0", 68)).is_err());
        assert!(parse_drives(&p[..100]).is_err());
    }

    #[test]
    fn verify_bitmaps_are_read_by_bit_order() {
        // COUNT 11 makes each bitmap 4 bytes.
        assert_eq!(bitmap_len(11), 4);
        assert_eq!(bitmap_len(32), 4);
        assert_eq!(bitmap_len(33), 8);
        assert_eq!(bitmap_len(1760), 220);
        let r = [0, 0, 0, 2, 0x18, 0x04, 0, 0, 0x80, 0, 0, 0];
        let track = Track::new(6, Some(1), 11, 512);
        assert_eq!(set_sectors(&r[4..], &track), [3, 4, 10]);
        assert_eq!(set_sectors(&r[8..], &track), [7]);
        assert_eq!(retries(&r), 2);
        let from_one = Track {
            first_sector: 1,
            ..track
        };
        assert_eq!(set_sectors(&r[8..], &from_one), [8]);
    }

    #[test]
    fn a_sector_range_has_the_drives_own_address() {
        let track = Track::new(260, Some(1), 11, 512);
        let want = [4, 9, 2, 0, 0, 0, 0, 5, 1, 4, 1, 0, 0, 3, 0, 0];
        assert_eq!(range(4, 9, 512, 5, address(0, &track, 3)), want);
        let commodore = Track::new(18, None, 19, 256);
        assert_eq!(address(0, &commodore, 1), [0, 18, 0, 0, 0, 1, 0, 0]);
        assert_eq!(address(1, &commodore, 1), [0, 18, 0, 1, 0, 1, 0, 0]);
    }

    #[test]
    fn suspend_request_layout() {
        let s = Suspend {
            cmd_resp: LEAVE_CMD_RESP_RESTORE,
            ram_slot: 1,
            offset: 0x3FFF8,
            resume_value: vec![0x52, 0x45, 0x53, 0x55, 0x4D],
            reboot_value: vec![0x52, 0x45, 0x42, 0x4F, 0x4F],
            restore: vec![0xFF; 5],
        };
        let want: Vec<u8> = [
            &[0x02, 0x01, 0, 0, 0x00, 0x03, 0xFF, 0xF8][..],
            &[0, 5, 0, 0, 0x52, 0x45, 0x53, 0x55, 0x4D, 0, 0, 0],
            &[0, 5, 0, 0, 0x52, 0x45, 0x42, 0x4F, 0x4F, 0, 0, 0],
            &[0, 5, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0],
        ]
        .concat();
        assert_eq!(s.payload().unwrap(), want);
        let s = Suspend {
            restore: vec![],
            ..s
        };
        assert_eq!(s.payload().unwrap().len(), 8 + 12 + 12 + 4);
    }
}

#[cfg(all(test, unix))]
pub(crate) mod tests {
    use super::*;
    use crate::sim::{self, Action, Amiga, Config, Request};
    use std::fs::OpenOptions;
    use std::path::PathBuf;

    /// Requests the simulator received, as (MESSAGE_TYPE, SEQ).
    pub(crate) type Seen = Arc<Mutex<Vec<(u8, u16)>>>;

    pub(crate) struct Setup {
        image: PathBuf,
        seen: Seen,
    }

    fn image_path(name: &str) -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("build/test-tmp")
            .join(name)
    }

    /// Writes the image file `name`, which only one test can use because the tests run together.
    fn image(name: &str, sectors: usize) -> PathBuf {
        static USERS: std::sync::Mutex<BTreeMap<String, Option<String>>> = std::sync::Mutex::new(BTreeMap::new());
        let test = std::thread::current().name().map(String::from);
        let user = USERS.lock().unwrap().entry(name.into()).or_insert_with(|| test.clone()).clone();
        assert_eq!(user, test, "another test uses {name}");
        let path = image_path(name);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let bytes: Vec<u8> = (0..sectors * HARD_DISK_SECTOR)
            .map(|i| (i ^ ((i >> 9) * 13)) as u8)
            .collect();
        std::fs::write(&path, bytes).unwrap();
        path
    }

    /// Starts the simulator on a pseudo-terminal serving a new image as HD0.
    /// `script` returns the faults for each request.
    pub(crate) fn sim(
        name: &str,
        cfg: impl FnOnce(&mut Config),
        script: impl FnMut(&Request) -> Vec<Action> + Send + 'static,
    ) -> (Box<dyn SerialPort>, Setup) {
        serve(sim::pair(), name, cfg, script)
    }

    /// As `sim`, on a clock that only the test and the simulator move.
    fn timed(
        name: &str,
        cfg: impl FnOnce(&mut Config),
        script: impl FnMut(&Request) -> Vec<Action> + Send + 'static,
    ) -> (Box<dyn SerialPort>, Setup) {
        serve(sim::clock::pair(), name, cfg, script)
    }

    fn serve(
        (sim_end, client_end): (impl SerialPort + 'static, impl SerialPort + 'static),
        name: &str,
        cfg: impl FnOnce(&mut Config),
        mut script: impl FnMut(&Request) -> Vec<Action> + Send + 'static,
    ) -> (Box<dyn SerialPort>, Setup) {
        let path = image(name, 2048);
        let seen: Seen = Arc::default();
        let log = seen.clone();
        let mut c = Config {
            drives: [
                Some(
                    OpenOptions::new()
                        .read(true)
                        .write(true)
                        .open(&path)
                        .unwrap(),
                ),
                None,
            ],
            script: Some(Box::new(move |r| {
                log.lock().unwrap().push((r.message_type, r.seq));
                script(r)
            })),
            ..Config::default()
        };
        cfg(&mut c);
        thread::spawn(move || Amiga::new(sim_end, c).run());
        (Box::new(client_end), Setup { image: path, seen })
    }

    impl PipeBackend {
        /// Opens a session on `port` and identifies the drive `name`.
        pub(crate) fn start(port: Box<dyn SerialPort>, name: &str) -> io::Result<Self> {
            Connection::on(port).drive(name)
        }
    }

    fn start(
        name: &str,
        script: impl FnMut(&Request) -> Vec<Action> + Send + 'static,
    ) -> (PipeBackend, Setup) {
        let (port, s) = timed(name, |_| {}, script);
        (PipeBackend::start(port, "hd0").unwrap(), s)
    }

    /// A script that applies `fault` to the first request with
    /// `message_type`.
    pub(crate) fn first(message_type: u8, fault: Action) -> impl FnMut(&Request) -> Vec<Action> + Send + 'static {
        let mut done = false;
        move |r| {
            if r.message_type == message_type && !done {
                done = true;
                vec![fault.clone()]
            } else {
                vec![]
            }
        }
    }

    /// A script that applies `fault` to every request with `message_type`.
    pub(crate) fn every(message_type: u8, fault: Action) -> impl FnMut(&Request) -> Vec<Action> + Send + 'static {
        move |r| {
            if r.message_type == message_type {
                vec![fault.clone()]
            } else {
                vec![]
            }
        }
    }

    fn file_sectors(s: &Setup, lba: usize, n: usize) -> Vec<u8> {
        std::fs::read(&s.image).unwrap()[lba * HARD_DISK_SECTOR..(lba + n) * HARD_DISK_SECTOR].to_vec()
    }

    pub(crate) fn types(s: &Setup) -> Vec<u8> {
        s.seen.lock().unwrap().iter().map(|r| r.0).collect()
    }

    fn count(s: &Setup, message_type: u8) -> usize {
        types(s).iter().filter(|&&c| c == message_type).count()
    }

    #[test]
    fn requests_end_with_a_side() {
        let of = |first, count| split(Run { first, count }, 20).iter().map(|r| (r.first, r.count)).collect::<Vec<_>>();
        assert_eq!(of(0, 40), [(0, 20), (20, 20)]);
        assert_eq!(of(5, 30), [(5, 15), (20, 15)]);
        assert_eq!(of(19, 1), [(19, 1)]);
        assert_eq!(of(20, 20), [(20, 20)]);
        assert_eq!(modules::side("73,COPYRIGHT CBM DOS V10 1581,00,00"), Some(20));
        assert_eq!(modules::side("73,CBM DOS V2.6 1541,00,00"), None);
    }

    #[test]
    fn every_command_in_a_session() {
        let (mut b, s) = start("cmds.img", |_| vec![]);
        assert_eq!(b.sector_count(), 2048);
        assert_eq!(b.max_sectors(), 127);
        assert_eq!(b.name(), "HD0");
        assert!(b.floppy().is_none());
        let mut buf = vec![0u8; 127 * HARD_DISK_SECTOR];
        b.read(100, &mut buf).unwrap();
        assert_eq!(buf, file_sectors(&s, 100, 127));
        let data: Vec<u8> = (0..3 * HARD_DISK_SECTOR).map(|i| (i * 31) as u8).collect();
        b.write(2045, &data).unwrap();
        assert_eq!(file_sectors(&s, 2045, 3), data);
        assert_eq!(
            types(&s),
            [HELLO, GET_CAPABILITIES, LIST_DRIVES, LIST_DRIVES, IDENTIFY, READ, WRITE, FLUSH]
        );
        let seen = s.seen.lock().unwrap().clone();
        for w in seen.windows(2) {
            assert_eq!(w[1].1, w[0].1.wrapping_add(1));
        }
    }

    #[test]
    fn drive_names_match_regardless_of_case() {
        let (port, _) = timed("case.img", |_| {}, |_| vec![]);
        assert_eq!(PipeBackend::start(port, "Hd0").unwrap().name(), "HD0");
    }

    #[test]
    fn a_drive_of_an_unknown_type_is_read_and_written_by_lba() {
        let (port, s) = timed("kind.img", |c| c.ide_type = 0x7E, |_| vec![]);
        let mut b = PipeBackend::start(port, "hd0").unwrap();
        assert!(b.floppy().is_none());
        let mut buf = vec![0u8; 4 * HARD_DISK_SECTOR];
        b.read(1000, &mut buf).unwrap();
        assert_eq!(buf, file_sectors(&s, 1000, 4));
        b.write(7, &[0x3C; HARD_DISK_SECTOR]).unwrap();
        assert_eq!(file_sectors(&s, 7, 1), [0x3C; HARD_DISK_SECTOR]);
    }

    #[test]
    fn idle_session_is_kept_alive_with_nop() {
        let (_b, s) = start("nop.img", |_| vec![]);
        thread::sleep(Duration::from_millis(2600));
        assert!(count(&s, NOP) >= 4, "{:?}", types(&s));
    }

    #[test]
    fn a_later_major_version_fails() {
        let (port, _) = timed("ver.img", |c| c.version = [2, 0], |_| vec![]);
        let e = PipeBackend::start(port, "hd0").err().unwrap();
        assert_eq!(
            e.to_string(),
            format!("or-dm {CLIENT_VERSION} is too old for the Disk Manager ROM. Update or-dm.")
        );
    }

    #[test]
    fn an_earlier_major_version_fails() {
        let (port, _) = timed("ver0.img", |c| c.version = [0, 9], |_| vec![]);
        let e = PipeBackend::start(port, "hd0").err().unwrap();
        assert_eq!(
            e.to_string(),
            format!("The Disk Manager ROM is too old for or-dm {CLIENT_VERSION}. Update the Disk Manager ROM.")
        );
    }

    /// BAD_VERSION without the Disk Manager ROM's version is reported as any
    /// other failed HELLO.
    #[test]
    fn bad_version_without_a_version_fails() {
        let (port, _) = timed("ver1.img", |_| {}, every(HELLO, Action::Status(BAD_VERSION)));
        let e = PipeBackend::start(port, "hd0").err().unwrap();
        assert_eq!(e.to_string(), "Disk Manager protocol error: HELLO rejected with BAD_VERSION");
    }

    #[test]
    fn a_later_minor_version_works() {
        let (port, _) = timed("minor.img", |c| c.version = [1, 7], |_| vec![]);
        PipeBackend::start(port, "hd0").unwrap();
    }

    #[test]
    fn a_drive_of_an_unknown_addressing_is_not_used() {
        let (port, s) = timed("addressing.img", |c| c.ide_addressing = 0x03, |_| vec![]);
        let e = PipeBackend::start(port, "hd0").err().unwrap();
        assert_eq!(e.to_string(), format!("HD0: or-dm {CLIENT_VERSION} is too old for this drive. Update or-dm."));
        assert_eq!(count(&s, IDENTIFY), 0);
    }

    #[test]
    fn missing_drive_fails() {
        let (port, _) = timed("hd1.img", |_| {}, |_| vec![]);
        let e = PipeBackend::start(port, "hd1").err().unwrap();
        assert_eq!(e.kind(), io::ErrorKind::NotFound);
        assert_eq!(e.to_string(), "HD1: not detected\nDetected drives: HD0");
    }

    #[test]
    fn hello_is_retransmitted_until_a_response_arrives() {
        let (port, s) = timed(
            "hello.img",
            |_| {},
            |r| {
                if r.message_type == HELLO && r.index < 3 {
                    vec![Action::Ignore]
                } else {
                    vec![]
                }
            },
        );
        let t = Instant::now();
        PipeBackend::start(port, "hd0").unwrap();
        assert!(t.elapsed() >= Duration::from_secs(3));
        let seen = s.seen.lock().unwrap().clone();
        assert_eq!(&seen[..4], &[(HELLO, seen[0].1); 4]);
    }

    #[test]
    fn log_text_between_frames_is_skipped() {
        let (mut b, s) = start(
            "log.img",
            every(READ, Action::Log(0, "\r\nOne ROM: \u{A5}\u{A5} log\r\n".into())),
        );
        let mut buf = vec![0u8; 4 * HARD_DISK_SECTOR];
        b.read(0, &mut buf).unwrap();
        assert_eq!(buf, file_sectors(&s, 0, 4));
        assert_eq!(count(&s, READ), 1);
    }

    /// Each fault is applied to the first READ response only.
    fn retransmits_once(name: &str, fault: Action) -> Duration {
        let (mut b, s) = start(name, first(READ, fault));
        let mut buf = vec![0u8; 2 * HARD_DISK_SECTOR];
        let t = Instant::now();
        b.read(7, &mut buf).unwrap();
        let took = t.elapsed();
        assert_eq!(buf, file_sectors(&s, 7, 2));
        let reads: Vec<_> = s
            .seen
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r.0 == READ)
            .copied()
            .collect();
        assert_eq!(reads.len(), 2);
        assert_eq!(reads[0], reads[1], "a retransmission repeats SEQ");
        took
    }

    #[test]
    fn log_text_inside_a_frame_is_retransmitted() {
        retransmits_once("log-in.img", Action::Log(100, "One ROM error\r\n".into()));
    }

    #[test]
    fn corrupt_payload_is_retransmitted_at_once() {
        assert!(retransmits_once("pcrc.img", Action::Corrupt(300)) < Duration::from_secs(1));
    }

    #[test]
    fn bad_frame_is_retransmitted_at_once() {
        assert!(retransmits_once("bf.img", Action::Status(BAD_FRAME)) < Duration::from_secs(1));
    }

    #[test]
    fn truncated_response_is_retransmitted_after_t_payload() {
        let took = retransmits_once("trunc.img", Action::Truncate(500));
        let t = t_payload(2 * HARD_DISK_SECTOR);
        assert!(took >= t && took < t + Duration::from_secs(1), "{took:?}");
    }

    #[test]
    fn dropped_payload_byte_is_retransmitted_after_t_payload() {
        let took = retransmits_once("drop.img", Action::Drop(20));
        assert!(took >= t_payload(2 * HARD_DISK_SECTOR), "{took:?}");
    }

    #[test]
    fn lost_header_is_retransmitted_after_t_resp() {
        let took = retransmits_once("hcrc.img", Action::Corrupt(3));
        assert!(
            took >= T_RESP && took < T_RESP + Duration::from_secs(1),
            "{took:?}"
        );
    }

    #[test]
    fn lost_response_after_execution_is_retransmitted() {
        retransmits_once("noresp.img", Action::NoResponse);
    }

    #[test]
    fn progress_restarts_t_resp() {
        let (mut b, s) = start("progress.img", first(READ, Action::Delay(Duration::from_secs(13))));
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        let t = Instant::now();
        b.read(3, &mut buf).unwrap();
        assert!(t.elapsed() >= Duration::from_secs(13));
        assert_eq!(buf, file_sectors(&s, 3, 1));
        assert_eq!(count(&s, READ), 1, "no retransmission");
    }

    #[test]
    fn progress_reports_the_sectors_done() {
        let (mut port, _) = timed(
            "progress-done.img",
            |c| c.poll = Duration::from_millis(500),
            first(WRITE_TEST_PATTERN, Action::Delay(Duration::from_millis(2200))),
        );
        assert_eq!(exchange(&mut port, &hello(1), WAIT), [(HELLO | RESPONSE, 1, OK)]);
        let req = pattern(WRITE_TEST_PATTERN, 2, 0, RANDOM, 100, 0, 1);
        let r = frames(&mut port, &req, Duration::from_millis(3000));
        let done: Vec<(u32, u32)> = r
            .iter()
            .filter(|(h, p)| h.message_type == NOTIFICATION && p[0] == NOTIFY_PROGRESS)
            .map(|(_, p)| (u32::from_be_bytes(p[4..8].try_into().unwrap()), u32::from_be_bytes(p[8..12].try_into().unwrap())))
            .collect();
        assert_eq!(done.len(), 4, "{done:?}");
        assert!(done.windows(2).all(|w| w[0].0 < w[1].0), "{done:?}");
        assert!(done.iter().all(|&(d, t)| d > 0 && d < t && t == 100), "{done:?}");
        assert_eq!(r.last().unwrap().0.status, OK);
    }

    #[test]
    fn amiga_closes_an_idle_session_without_a_byte_arriving() {
        let adf = image("idle-df0.adf", 1760);
        let floppies: sim::Floppies = Arc::default();
        let fl = floppies.clone();
        let (mut port, _) = timed(
            "idle-hd0.img",
            move |c| {
                c.t_session = Duration::from_millis(800);
                c.poll = Duration::from_millis(100);
                fl.lock().unwrap()[0] = Some(sim::Floppy {
                    disk: Some(OpenOptions::new().read(true).write(true).open(&adf).unwrap()),
                    ..sim::Floppy::default()
                });
                c.floppies = fl;
            },
            |_| vec![],
        );
        assert_eq!(exchange(&mut port, &hello(1), WAIT), [(HELLO | RESPONSE, 1, OK)]);
        thread::sleep(Duration::from_millis(1200));
        floppies.lock().unwrap()[0].as_mut().unwrap().insert(None);
        // A MEDIA_CHANGED would arrive within a poll.
        assert_eq!(exchange(&mut port, &[], Duration::from_millis(500)), []);
        let nop = frame::encode(NOP, 2, 0, &[]);
        assert_eq!(exchange(&mut port, &nop, WAIT), [(NOP | RESPONSE, 2, NO_SESSION)]);
    }

    #[test]
    fn a_command_longer_than_t_resp_without_progress_is_retransmitted() {
        let (port, s) = timed(
            "no-progress.img",
            |c| c.poll = Duration::from_secs(60),
            first(READ, Action::Delay(Duration::from_secs(12))),
        );
        let mut b = PipeBackend::start(port, "hd0").unwrap();
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        b.read(3, &mut buf).unwrap();
        // The simulator reads the retransmissions before the next READ, and
        // that READ's response follows the kept responses to them.
        b.read(4, &mut buf).unwrap();
        assert_eq!(buf, file_sectors(&s, 4, 1));
        let reads: Vec<u16> = s.seen.lock().unwrap().iter().filter(|r| r.0 == READ).map(|r| r.1).collect();
        let (first, next) = (reads[0], reads[0].wrapping_add(1));
        assert_eq!(reads, [first, first, first, next]);
    }

    /// A notification frame.
    fn notification(seq: u16, payload: &[u8]) -> Vec<u8> {
        sim::encode(NOTIFICATION, seq, 0, payload)
    }

    #[test]
    fn unknown_and_short_notifications_are_ignored() {
        let (mut b, s) = start(
            "notify.img",
            every(
                READ,
                Action::Raw(
                    [
                        notification(0, &[0x7E, 0, 0, 0, 1, 2, 3, 4]),
                        notification(0, &[NOTIFY_PROGRESS, 0, 0, 0]),
                        notification(0, &[NOTIFY_MEDIA_CHANGED, 0, 0, 0]),
                    ]
                    .concat(),
                ),
            ),
        );
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        b.read(9, &mut buf).unwrap();
        assert_eq!(buf, file_sectors(&s, 9, 1));
        assert_eq!(count(&s, READ), 1);
        assert!(!b.take_media_changed());
    }

    #[test]
    fn media_changed_is_recorded_for_its_drive() {
        let (mut b, _) = start(
            "notify-mc.img",
            every(
                READ,
                Action::Raw(
                    [
                        notification(0, &[NOTIFY_MEDIA_CHANGED, 0, 0, 0, 3, 0, 0, 0]),
                        notification(0, &[NOTIFY_MEDIA_CHANGED, 0, 0, 0, 0, 0, 0, 0]),
                    ]
                    .concat(),
                ),
            ),
        );
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        b.read(0, &mut buf).unwrap();
        assert!(b.take_media_changed());
        assert!(!b.take_media_changed());
        assert!(b.link.lock().unwrap().media_changed.contains(&3));
    }

    #[test]
    fn session_ends_when_retransmissions_are_used_up() {
        let (mut b, s) = start("retries.img", every(READ, Action::Truncate(100)));
        let ended = b.ended();
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        let e = b.read(0, &mut buf).unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::NotConnected);
        assert_eq!(ended.reason().unwrap(), "The Amiga stopped responding.\nReset the Amiga.");
        assert_eq!(count(&s, READ), 1 + MAX_RETRANSMITS as usize);
        thread::sleep(Duration::from_millis(1500));
        assert!(b.read(0, &mut buf).is_err());
        assert_eq!(types(&s).last(), Some(&READ), "nothing sent after the end");
    }

    #[test]
    fn reset_mid_use_ends_the_session() {
        let (mut b, s) = start("reset.img", every(WRITE, Action::Reset));
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        b.read(0, &mut buf).unwrap();
        let before = file_sectors(&s, 1, 1);
        let e = b.write(1, &[0x55; HARD_DISK_SECTOR]).unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::NotConnected);
        assert_eq!(b.ended().reason().unwrap(), "Lost connection to the Amiga. Try again.");
        assert_eq!(file_sectors(&s, 1, 1), before);
        thread::sleep(Duration::from_millis(1500));
        assert!(b.read(0, &mut buf).is_err());
        assert_eq!(count(&s, HELLO), 1, "no new session");
    }

    #[test]
    fn reset_while_idle_ends_the_session_through_nop() {
        let (b, s) = start("reset-idle.img", every(NOP, Action::Reset));
        let ended = b.ended();
        let t = Instant::now();
        while ended.reason().is_none() && t.elapsed() < Duration::from_secs(2) {
            thread::sleep(Duration::from_millis(10));
        }
        assert!(t.elapsed() < Duration::from_secs(2));
        assert_eq!(ended.wait(), "Lost connection to the Amiga. Try again.");
        assert_eq!(count(&s, HELLO), 1);
    }

    #[test]
    fn media_changed_fails_the_call_only() {
        let (mut b, _) = start("media.img", first(READ, Action::Status(MEDIA_CHANGED)));
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        let e = b.read(0, &mut buf).unwrap_err();
        assert_eq!(Fault::of(&e), Some(Fault::MediaChanged));
        assert!(b.ended().reason().is_none());
        b.read(0, &mut buf).unwrap();
    }

    #[test]
    fn drive_failure_messages() {
        let ide = |status, ata, done, elapsed_ms| Fault::Drive {
            drive: "HD0".into(),
            status,
            ata,
            done,
            elapsed_ms,
            message: String::new(),
            place: None,
            write: false,
        };
        assert_eq!(
            ide(DRIVE_TIMEOUT, [0; 3], Some(12), 5000).to_string(),
            "HD0: drive timeout after 5000 ms, 12 sectors read"
        );
        assert_eq!(
            ide(DRIVE_ERROR, [0xC4, 0x51, 0x04], Some(12), 120).to_string(),
            "HD0: drive error after 120 ms: ATA command 0xc4, status 0x51, error 0x04, 12 sectors read"
        );
        assert_eq!(
            ide(DRIVE_ERROR, [0xCA, 0x51, 0x04], None, 120).to_string(),
            "HD0: drive error after 120 ms: ATA command 0xca, status 0x51, error 0x04"
        );
        assert_eq!(
            ide(DRIVE_TIMEOUT, [0; 3], Some(1), 65535).to_string(),
            "HD0: drive timeout after 65 s or more, 1 sector read"
        );
        assert_eq!(
            ide(0x2F, [0; 3], None, 120).to_string(),
            "HD0: drive failure 0x2f after 120 ms"
        );
        let floppy = |sector, write| Fault::Drive {
            drive: "DF0".into(),
            status: TRACK_ERROR,
            ata: [0; 3],
            done: Some(3),
            elapsed_ms: 1840,
            message: String::new(),
            place: Some(("6 side 0".into(), sector)),
            write,
        };
        assert_eq!(floppy(Some(3), false).to_string(), "DF0: track 6 side 0: sector 3 unreadable after 1840 ms");
        assert_eq!(floppy(None, true).to_string(), "DF0: track 6 side 0: write failed after 1840 ms");
        let commodore = |sector, write, message: &str| Fault::Drive {
            drive: "8".into(),
            status: DRIVE_ERROR,
            ata: [0; 3],
            done: Some(0),
            elapsed_ms: 1840,
            message: message.into(),
            place: Some(("17".into(), sector)),
            write,
        };
        assert_eq!(
            commodore(Some(5), false, "23,READ ERROR,17,05").to_string(),
            "8: track 17: sector 5 unreadable after 1840 ms: 23,READ ERROR,17,05"
        );
        assert_eq!(
            commodore(Some(5), true, "25,WRITE ERROR,17,05").to_string(),
            "8: track 17: sector 5 write failed after 1840 ms: 25,WRITE ERROR,17,05"
        );
        assert_eq!(ide(DRIVE_ABSENT, [0; 3], None, 5).to_string(), "HD0: drive not responding");
    }

    #[test]
    fn drive_error_fails_the_call_only() {
        let (mut b, s) = start("driveerr.img", first(READ, Action::Status(DRIVE_ERROR)));
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        let e = b.read(0, &mut buf).unwrap_err();
        assert_eq!(e.to_string(), "HD0: drive error after 0 ms, 0 sectors read");
        assert!(b.ended().reason().is_none());
        b.read(0, &mut buf).unwrap();
        assert_eq!(buf, file_sectors(&s, 0, 1));
    }

    #[test]
    fn write_completes_only_once_the_amiga_responds() {
        let (mut b, s) = start("slowwrite.img", every(WRITE, Action::Delay(Duration::from_secs(2))));
        let t = Instant::now();
        b.write(9, &[0xAA; HARD_DISK_SECTOR]).unwrap();
        assert!(t.elapsed() >= Duration::from_secs(2));
        assert_eq!(file_sectors(&s, 9, 1), [0xAA; HARD_DISK_SECTOR]);
    }

    #[test]
    fn failed_write_is_an_error() {
        let (mut b, _) = start("writeerr.img", every(WRITE, Action::Status(OUT_OF_RANGE)));
        let e = b.write(0, &[0; HARD_DISK_SECTOR]).unwrap_err();
        assert!(e.to_string().contains("OUT_OF_RANGE"), "{e}");
    }

    #[test]
    fn port_lost_ends_the_session() {
        let (mut b, _) = start("lost.img", every(READ, Action::Exit));
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        let e = b.read(0, &mut buf).unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::NotConnected);
        assert!(b.ended().reason().unwrap().contains("serial port"), "{e}");
    }

    /// A response the Disk Manager ROM abandoned, waiting in channel 0 when the
    /// client opens the port.
    #[test]
    fn stale_partial_frame_is_dropped_after_t_payload() {
        let mut stale = sim::encode(0x84, 0x0000, 0, &[0x11; 4096]);
        stale.truncate(1000);
        let (port, _) = timed(
            "stale.img",
            |_| {},
            move |r| {
                if r.index == 0 {
                    vec![Action::Raw(stale.clone())]
                } else {
                    vec![]
                }
            },
        );
        let t = Instant::now();
        PipeBackend::start(port, "hd0").unwrap();
        let took = t.elapsed();
        assert!(
            took >= t_payload(4096) && took < Duration::from_secs(4),
            "{took:?}"
        );
    }

    #[test]
    fn dropped_byte_at_amiga_rate() {
        let (port, s) = timed(
            "rate.img",
            |c| {
                c.tx_byte = Duration::from_micros(80);
                c.rx_byte = Duration::from_micros(80);
            },
            first(READ, Action::Drop(20)),
        );
        let mut b = PipeBackend::start(port, "hd0").unwrap();
        let mut buf = vec![0u8; 16 * HARD_DISK_SECTOR];
        b.read(320, &mut buf).unwrap();
        assert_eq!(buf, file_sectors(&s, 320, 16));
        assert_eq!(count(&s, READ), 2);
    }

    #[test]
    fn random_faults_are_recovered() {
        let (port, s) = timed(
            "rand.img",
            |c| {
                c.tx_byte = Duration::from_micros(10);
                c.drop_ppm = 2;
                c.corrupt_ppm = 2;
                c.log_ppm = 2;
                c.seed = 95719;
            },
            |_| vec![],
        );
        let mut b = PipeBackend::start(port, "hd0").unwrap();
        let mut buf = vec![0u8; 16 * HARD_DISK_SECTOR];
        for i in 0..100 {
            b.read(i * 16, &mut buf).unwrap();
            assert_eq!(buf, file_sectors(&s, i as usize * 16, 16));
        }
        assert!(count(&s, READ) > 100);
    }

    /// A READ response whose sector data contains a response frame matching the
    /// outstanding request, as a sector with a captured response would. `fault`
    /// is applied to the first READ response.
    fn captured_response_in_data(name: &'static str, fault: Action) -> Duration {
        let mut done = false;
        let (mut b, s) = start(name, move |r| {
            if r.message_type != READ || done {
                return vec![];
            }
            done = true;
            let f = OpenOptions::new()
                .write(true)
                .open(image_path(name))
                .unwrap();
            let captured = sim::encode(READ | RESPONSE, r.seq, 0, &[1, 2, 3, 4]);
            std::os::unix::fs::FileExt::write_all_at(&f, &captured, 7 * 512 + 64).unwrap();
            vec![fault.clone()]
        });
        let mut buf = vec![0u8; 2 * HARD_DISK_SECTOR];
        let t = Instant::now();
        b.read(7, &mut buf).unwrap();
        let took = t.elapsed();
        assert_eq!(buf, file_sectors(&s, 7, 2));
        assert_eq!(count(&s, READ), 2);
        took
    }

    #[test]
    fn frame_in_data_of_a_response_failing_pcrc_is_ignored() {
        captured_response_in_data("captured-pcrc.img", Action::Corrupt(500));
    }

    #[test]
    fn frame_in_data_of_a_truncated_response_is_ignored() {
        let took = captured_response_in_data("captured-trunc.img", Action::Truncate(600));
        assert!(took >= t_payload(2 * HARD_DISK_SECTOR), "{took:?}");
    }

    /// Writes `bytes` to the simulator and returns each frame that arrives
    /// within `wait`, as its header and payload.
    fn frames(port: &mut Box<dyn SerialPort>, bytes: &[u8], wait: Duration) -> Vec<(Header, Vec<u8>)> {
        let mut written = 0;
        while written < bytes.len() {
            port.set_timeout(Duration::from_secs(1)).unwrap();
            match port.write(&bytes[written..]) {
                Ok(n) => written += n,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {}
                Err(e) => panic!("{e}"),
            }
        }
        let end = Instant::now() + wait;
        let mut rx = Vec::new();
        let mut buf = [0u8; 4096];
        while let Some(left) = end.checked_duration_since(Instant::now()) {
            port.set_timeout(left.max(Duration::from_millis(1)))
                .unwrap();
            if let Ok(n) = port.read(&mut buf) {
                rx.extend_from_slice(&buf[..n]);
            }
        }
        let mut out = Vec::new();
        let mut i = 0;
        while i + HEADER_LEN <= rx.len() {
            match Header::parse(&rx[i..]) {
                Some(h) if rx[i] == SOF => {
                    out.push((h, rx[i + HEADER_LEN..(i + HEADER_LEN + h.len).min(rx.len())].to_vec()));
                    i += h.frame_len();
                }
                _ => i += 1,
            }
        }
        out
    }

    /// As `frames`, returning the MESSAGE_TYPE, SEQ and STATUS of each.
    fn exchange(port: &mut Box<dyn SerialPort>, bytes: &[u8], wait: Duration) -> Vec<(u8, u16, u8)> {
        frames(port, bytes, wait)
            .into_iter()
            .map(|(h, _)| (h.message_type, h.seq, h.status))
            .collect()
    }

    const WAIT: Duration = Duration::from_millis(300);

    fn hello(seq: u16) -> Vec<u8> {
        frame::encode(HELLO, seq, 0, &[1, 0, 0, 0])
    }

    /// READ or WRITE.
    fn rw(message_type: u8, seq: u16, drive: u8, count: u16, lba: u64, data: &[u8]) -> Vec<u8> {
        let mut p = range(drive, 0, HARD_DISK_SECTOR, count as u32, lba.to_be_bytes()).to_vec();
        p.extend_from_slice(data);
        frame::encode(message_type, seq, 0, &p)
    }

    /// WRITE_TEST_PATTERN or VERIFY_TEST_PATTERN with RANDOM.
    fn pattern(message_type: u8, seq: u16, drive: u8, generator: u8, count: u32, lba: u64, seed: u32) -> Vec<u8> {
        let mut p = range(drive, generator, HARD_DISK_SECTOR, count, lba.to_be_bytes()).to_vec();
        p.extend_from_slice(&[0, 8, 0, 0]);
        p.extend_from_slice(&seed.to_be_bytes());
        p.extend_from_slice(&0u32.to_be_bytes());
        frame::encode(message_type, seq, 0, &p)
    }

    #[test]
    fn amiga_discards_a_request_failing_pcrc_without_searching_it() {
        let (mut port, s) = timed("amiga-pcrc.img", |_| {}, |_| vec![]);
        assert_eq!(exchange(&mut port, &hello(1), WAIT), [(HELLO | RESPONSE, 1, OK)]);
        let mut data = vec![0u8; HARD_DISK_SECTOR];
        let nop = frame::encode(NOP, 3, 0, &[]);
        data[64..64 + nop.len()].copy_from_slice(&nop);
        let mut req = rw(WRITE, 2, 0, 1, 0, &data);
        let last = req.len() - 1;
        req[last] ^= 0xFF;
        assert_eq!(
            exchange(&mut port, &req, WAIT),
            [(WRITE | RESPONSE, 2, BAD_FRAME)]
        );
        let nop = frame::encode(NOP, 4, 0, &[]);
        assert_eq!(exchange(&mut port, &nop, WAIT), [(NOP | RESPONSE, 4, OK)]);
        assert_eq!(types(&s), [HELLO, NOP]);
    }

    #[test]
    fn amiga_skips_a_request_too_long_to_receive() {
        let (mut port, s) = timed("amiga-len.img", |c| c.max_data = HARD_DISK_SECTOR, |_| vec![]);
        assert_eq!(exchange(&mut port, &hello(1), WAIT), [(HELLO | RESPONSE, 1, OK)]);
        let mut data = vec![0u8; 2 * HARD_DISK_SECTOR];
        let nop = frame::encode(NOP, 3, 0, &[]);
        data[600..600 + nop.len()].copy_from_slice(&nop);
        let req = rw(WRITE, 2, 0, 2, 0, &data);
        assert_eq!(
            exchange(&mut port, &req, WAIT),
            [(WRITE | RESPONSE, 2, BAD_REQUEST)]
        );
        let nop = frame::encode(NOP, 4, 0, &[]);
        assert_eq!(exchange(&mut port, &nop, WAIT), [(NOP | RESPONSE, 4, OK)]);
        assert_eq!(types(&s), [HELLO, NOP]);
    }

    #[test]
    fn amiga_answers_a_request_too_long_with_the_header_status() {
        let (mut port, s) = timed("amiga-len-status.img", |c| c.max_data = HARD_DISK_SECTOR, |_| vec![]);
        let long = |mt: u8, seq: u16| frame::encode(mt, seq, 0, &[0; 2 * HARD_DISK_SECTOR + 16]);
        let mut check = checker(&mut port);
        check(long(WRITE, 1), NO_SESSION);
        check(long(0x40, 2), UNKNOWN_COMMAND);
        check(hello(3), OK);
        check(long(RESUME, 4), NOT_SUSPENDED);
        check(long(WRITE, 5), BAD_REQUEST);
        drop(check);
        // Not a request, so no response.
        assert_eq!(exchange(&mut port, &long(0x85, 6), WAIT), []);
        assert_eq!(types(&s), [HELLO]);
    }

    #[test]
    fn amiga_drops_a_frame_that_isnt_a_request() {
        let (mut port, s) = timed("amiga-not-request.img", |_| {}, |_| vec![]);
        assert_eq!(exchange(&mut port, &hello(1), WAIT), [(HELLO | RESPONSE, 1, OK)]);
        for mt in [0x00, 0x7F, NOP | RESPONSE, NOTIFICATION] {
            assert_eq!(exchange(&mut port, &frame::encode(mt, 2, 0, &[]), WAIT), [], "{mt:#04x}");
            let mut bad_pcrc = frame::encode(mt, 2, 0, &[0; 4]);
            bad_pcrc[20] ^= 1;
            assert_eq!(exchange(&mut port, &bad_pcrc, WAIT), [], "{mt:#04x} with a bad PCRC");
        }
        assert_eq!(exchange(&mut port, &frame::encode(NOP, 3, 0, &[]), WAIT), [(NOP | RESPONSE, 3, OK)]);
        assert_eq!(types(&s), [HELLO, NOP]);
    }

    /// Records the payload of every BYE the simulator receives.
    fn byes(name: &str, ignore: bool) -> (PipeBackend, Setup, Arc<Mutex<Vec<Vec<u8>>>>) {
        let got: Arc<Mutex<Vec<Vec<u8>>>> = Arc::default();
        let log = got.clone();
        let (b, s) = start(name, move |r| {
            if r.message_type != BYE {
                return vec![];
            }
            log.lock().unwrap().push(r.payload.clone());
            if ignore { vec![Action::Ignore] } else { vec![] }
        });
        (b, s, got)
    }

    #[test]
    fn bye_closes_the_session() {
        let (mut b, s, got) = byes("bye.img", false);
        let message = "HD0: drive error after 120 ms: ATA command 0xc4, status 0x51";
        b.link.lock().unwrap().bye(Reason::Error, message);
        let mut want = vec![ERROR, 0, 0, 0];
        want.extend_from_slice(&message.as_bytes()[..40]);
        assert_eq!(*got.lock().unwrap(), [want]);
        thread::sleep(Duration::from_millis(1500));
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        assert!(b.read(0, &mut buf).is_err());
        assert_eq!(types(&s).last(), Some(&BYE), "nothing sent after BYE");
    }

    #[test]
    fn bye_message_is_padded_and_made_ascii() {
        let (b, _, got) = byes("bye-ascii.img", false);
        b.link.lock().unwrap().bye(Reason::Aborted, "café\tdone");
        let mut want = vec![ABORTED, 0, 0, 0];
        want.extend_from_slice(b"caf? done");
        want.resize(44, b' ');
        assert_eq!(*got.lock().unwrap(), [want]);
    }

    #[test]
    fn bye_without_a_response_is_not_waited_for_long() {
        let (b, s, _) = byes("bye-lost.img", true);
        let t = Instant::now();
        b.link.lock().unwrap().bye(Reason::Finished, "");
        assert!(t.elapsed() < T_RESP_SHORT * (MAX_RETRANSMITS + 2), "{:?}", t.elapsed());
        assert_eq!(count(&s, BYE), 1 + MAX_RETRANSMITS as usize);
    }

    #[test]
    fn no_bye_once_the_session_has_ended() {
        let (mut b, s) = start("bye-ended.img", every(READ, Action::Status(NO_SESSION)));
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        assert!(b.read(0, &mut buf).is_err());
        b.link.lock().unwrap().bye(Reason::Error, "the Amiga has no session open");
        assert_eq!(count(&s, BYE), 0);
    }

    #[test]
    fn the_client_closes_the_session_it_opened() {
        let (port, s) = sim("bye-open.img", |_| {}, |_| vec![]);
        let path = port.name().unwrap();
        let b = PipeBackend::open(&path, "hd0", &[]).unwrap();
        bye(Reason::Finished, "");
        // The port is closed while something still has the link.
        assert!(b.link.lock().unwrap().port.is_none());
        open_port(&path).unwrap();
        assert_eq!(types(&s).last(), Some(&BYE));
        bye(Reason::Finished, "");
        assert_eq!(count(&s, BYE), 1, "one BYE");
    }

    /// Sends each request and checks the STATUS of its response.
    fn checker(port: &mut Box<dyn SerialPort>) -> impl FnMut(Vec<u8>, u8) + '_ {
        |req: Vec<u8>, status: u8| {
            let r = exchange(port, &req, WAIT);
            let seq = u16::from_be_bytes([req[2], req[3]]);
            assert_eq!(r, [(req[1] | RESPONSE, seq, status)], "request {:02X?}", &req[..4]);
        }
    }

    #[test]
    fn amiga_closes_the_session_on_bye() {
        let (mut port, _) = timed("amiga-bye.img", |_| {}, |_| vec![]);
        let mut check = checker(&mut port);
        let bye = |seq| frame::encode(BYE, seq, 0, &[FINISHED; 44]);
        check(bye(1), OK);
        check(hello(2), OK);
        check(frame::encode(BYE, 3, 0, &[FINISHED; 4]), BAD_REQUEST);
        check(frame::encode(NOP, 4, 0, &[]), OK);
        check(bye(5), OK);
        check(frame::encode(NOP, 6, 0, &[]), NO_SESSION);
    }

    #[test]
    fn amiga_closes_an_idle_session() {
        // The gaps between a frame's bytes are shorter than T_IDLE.
        let t_session = Duration::from_millis(1500);
        let (mut port, _) = timed("amiga-idle.img", |c| c.t_session = t_session, |_| vec![]);
        assert_eq!(exchange(&mut port, &hello(1), WAIT), [(HELLO | RESPONSE, 1, OK)]);
        let nop = frame::encode(NOP, 2, 0, &[]);
        thread::sleep(t_session / 2);
        assert_eq!(exchange(&mut port, &nop, WAIT), [(NOP | RESPONSE, 2, OK)]);
        // A byte arriving restarts the count.
        let nop = frame::encode(NOP, 3, 0, &[]);
        port.write_all(&nop[..1]).unwrap();
        thread::sleep(t_session / 2);
        port.write_all(&nop[1..2]).unwrap();
        thread::sleep(t_session / 2);
        assert_eq!(exchange(&mut port, &nop[2..], WAIT), [(NOP | RESPONSE, 3, OK)]);
        let nop = frame::encode(NOP, 4, 0, &[]);
        thread::sleep(t_session * 12 / 10);
        assert_eq!(exchange(&mut port, &nop, WAIT), [(NOP | RESPONSE, 4, NO_SESSION)]);
    }

    #[test]
    fn amiga_sends_the_first_status_that_applies() {
        let (mut port, _) = timed("amiga-order.img", |_| {}, |_| vec![]);
        let mut check = checker(&mut port);
        check(frame::encode(0x40, 1, 0, &[]), UNKNOWN_COMMAND);
        check(rw(READ, 2, 0, 1, 0, &[]), NO_SESSION);
        check(frame::encode(RESUME, 3, 0, &[]), NO_SESSION);
        check(hello(4), OK);
        check(frame::encode(RESUME, 5, 0, &[]), NOT_SUSPENDED);
        check(frame::encode(REBOOT, 6, 0, &[]), NOT_SUSPENDED);
        check(frame::encode(WRITE, 21, 0, &[0; 12]), BAD_REQUEST);
        // WRITE with COUNT 2 and one sector of DATA, to the absent HD1 and to
        // HD0.
        check(rw(WRITE, 22, 1, 2, 0, &[0; HARD_DISK_SECTOR]), BAD_REQUEST);
        check(rw(WRITE, 7, 0, 2, 0, &[0; HARD_DISK_SECTOR]), BAD_REQUEST);
        check(rw(READ, 8, 1, 1, 0, &[]), NO_DRIVE);
        // PARAMS_LEN 6, to the absent HD1.
        let mut odd = pattern(WRITE_TEST_PATTERN, 23, 1, RANDOM, 1, 0, 1);
        odd[HEADER_LEN + 17] = 6;
        check(frame::encode(WRITE_TEST_PATTERN, 23, 0, &odd[HEADER_LEN..odd.len() - 4]), BAD_REQUEST);
        check(pattern(WRITE_TEST_PATTERN, 9, 1, 0x02, 1, 0, 1), NO_DRIVE);
        check(pattern(WRITE_TEST_PATTERN, 10, 0, 0x02, 0, 0, 0), UNSUPPORTED);
        check(pattern(VERIFY_TEST_PATTERN, 11, 0, RANDOM, 1, 0, 0), BAD_REQUEST);
        check(pattern(VERIFY_TEST_PATTERN, 12, 0, RANDOM, 0, 1 << 40, 1), BAD_REQUEST);
        check(pattern(VERIFY_TEST_PATTERN, 13, 0, RANDOM, 1, 2048, 1), OUT_OF_RANGE);
        check(rw(READ, 14, 0, 0, 1 << 40, &[]), BAD_REQUEST);
        check(rw(READ, 15, 0, 1, 1 << 40, &[]), OUT_OF_RANGE);
        check(rw(READ, 16, 0, 1, 2047, &[]), OK);
        // A payload longer than the fields is accepted.
        check(frame::encode(IDENTIFY, 17, 0, &[0; 8]), OK);
        check(frame::encode(NOP, 18, 0, &[0; 4]), OK);
        check(frame::encode(IDENTIFY, 19, 0, &[]), BAD_REQUEST);
    }

    /// The warning is displayed once for a connection, by the first drive that is
    /// identified.
    #[test]
    fn a_slow_vic_20_is_reported_once() {
        let open = |machine: &'static str, slow_reason: u8| {
            let (port, _) = timed(
                "slow.img",
                |c| {
                    c.machine = machine;
                    c.slow_reason = slow_reason;
                    for d in c.commodores.lock().unwrap().iter_mut().take(2) {
                        *d = Some(sim::cbm::Cbm { disk: Some(blank("slow.d64")), ..Default::default() });
                    }
                },
                |_| vec![],
            );
            let c = Connection::on(port);
            c.session().unwrap();
            c
        };
        for (machine, slow_reason, want) in
            [("VIC-20", NOT_ENOUGH_RAM, true), ("VIC-20", 0, false), ("VIC-20", 2, false), ("C64", NOT_ENOUGH_RAM, false)]
        {
            let c = open(machine, slow_reason);
            assert!(!c.link.lock().unwrap().warned);
            c.identify_drive("8", &[]).unwrap();
            assert_eq!(c.link.lock().unwrap().warned, want, "{machine} {slow_reason}");
            c.identify_drive("9", &[]).unwrap();
            assert_eq!(c.link.lock().unwrap().slow_warning(slow_reason), None, "{machine} {slow_reason}");
        }
        let c = open("VIC-20", NOT_ENOUGH_RAM);
        let warning = c.link.lock().unwrap().slow_warning(NOT_ENOUGH_RAM);
        assert_eq!(warning, Some("Warning: Slow disk access. Use an 8K or larger RAM expansion in the VIC-20."));
    }

    /// A Disk Manager ROM without MODULE_INFO in its COMMANDS is sent no request for
    /// modules.
    #[test]
    fn a_rom_without_modules_is_sent_no_module() {
        let (port, s) = timed(
            "c64-no-modules.img",
            |c| {
                c.drives = [None, None];
                c.machine = "C64";
                let disk = Some(blank("c64-no-modules.d64"));
                c.commodores.lock().unwrap()[0] = Some(sim::cbm::Cbm { disk, ..Default::default() });
            },
            |_| vec![],
        );
        let c = Connection::on(port);
        c.session().unwrap();
        let mut b = c.identify_drive("8", &[]).unwrap();
        let mut buf = vec![0u8; 256];
        b.read(0, &mut buf).unwrap();
        b.write(0, &buf).unwrap();
        let seen = types(&s);
        assert!([MODULE_WRITE, MODULE_START, MODULE_LIST, MODULE_INFO].iter().all(|t| !seen.contains(t)), "{seen:?}");
    }

    /// A module that writes to a drive without its DOS is loaded after the drive's IDENTIFY.
    #[test]
    fn requests_have_several_sectors_once_a_module_writes() {
        let commodores: Arc<Mutex<Option<sim::Commodores>>> = Arc::default();
        let kept = commodores.clone();
        let (port, _) = timed(
            "c64-module-writes.img",
            |c| {
                c.drives = [None, None];
                c.machine = "C64";
                c.max_data = 3 * 256;
                let disk = Some(blank("c64-module-writes.d64"));
                c.commodores.lock().unwrap()[0] = Some(sim::cbm::Cbm { disk, formats_tracks: true, ..Default::default() });
                *kept.lock().unwrap() = Some(c.commodores.clone());
            },
            |_| vec![],
        );
        let c = Connection::on(port);
        c.session().unwrap();
        let mut b = c.identify_drive("8", &[]).unwrap();
        let track = commodore::d1541().track(1).unwrap().clone();
        let counts = |b: &PipeBackend| b.requests_for(&track, track.all(), Access::Write).iter().map(|r| r.count).collect::<Vec<_>>();
        assert_eq!(counts(&b), [1; 21]);
        commodores.lock().unwrap().as_ref().unwrap().lock().unwrap()[0].as_mut().unwrap().cylinders = 35;
        modules::Rom::started(&mut *b.link.lock().unwrap()).unwrap();
        b.prepare(Job::Write).unwrap();
        assert_eq!(counts(&b), [3; 7]);
    }

    #[test]
    fn amiga_format_track_has_an_id() {
        let (mut port, _) = timed(
            "amiga-format-track.img",
            |c| c.floppies.lock().unwrap()[0] = Some(sim::Floppy { disk: Some(blank("amiga-format-track.adf")), ..Default::default() }),
            |_| vec![],
        );
        let track = range(1, 0, HARD_DISK_SECTOR, 11, [0; 8]);
        let mut check = checker(&mut port);
        check(hello(1), OK);
        check(frame::encode(FORMAT_TRACK, 2, 0, &track), BAD_REQUEST);
        check(frame::encode(FORMAT_TRACK, 3, 0, &[&track[..], b"ID", &[0; 2]].concat()), OK);
    }

    /// A drive that compares the test pattern itself doesn't check the track. The
    /// drive's DOS does for WRITE_TEST_PATTERN.
    #[test]
    fn a_1541_verifies_a_track_the_disk_does_not_have() {
        let (mut port, _) = timed(
            "c64-verify.img",
            |c| {
                c.drives = [None, None];
                c.machine = "C64";
                let disk = Some(blank("c64-verify.d64"));
                c.commodores.lock().unwrap()[0] = Some(sim::cbm::Cbm { disk, ..Default::default() });
            },
            |_| vec![],
        );
        let request = |message_type: u8, seq: u16| {
            let mut p = range(0, RANDOM_SECTOR, 256, 17, [0, 40, 0, 0, 0, 0, 0, 0]).to_vec();
            p.extend_from_slice(&[0, 8, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0]);
            frame::encode(message_type, seq, 0, &p)
        };
        assert_eq!(exchange(&mut port, &hello(1), WAIT), [(HELLO | RESPONSE, 1, OK)]);
        let r = frames(&mut port, &request(VERIFY_TEST_PATTERN, 2), WAIT);
        let (h, payload) = &r[0];
        assert_eq!(h.status, OK);
        assert_eq!(payload[4..], [0xFF, 0xFF, 0x01, 0, 0, 0, 0, 0]);
        let write = exchange(&mut port, &request(WRITE_TEST_PATTERN, 3), WAIT);
        assert_eq!(write, [(WRITE_TEST_PATTERN | RESPONSE, 3, DRIVE_ERROR)]);
        // COMMAND_LEN is at most 255.
        let command = |seq: u16, len: u16| {
            let mut p = vec![0, 0, 0, 1];
            p.extend_from_slice(&len.to_be_bytes());
            p.resize(8 + 256, 0);
            frame::encode(DRIVE_COMMAND, seq, 0, &p)
        };
        for (seq, len, status) in [(4, 0, BAD_REQUEST), (5, 255, OK), (6, 256, BAD_REQUEST)] {
            assert_eq!(exchange(&mut port, &command(seq, len), WAIT), [(DRIVE_COMMAND | RESPONSE, seq, status)]);
        }
    }

    /// A blank DD disk.
    fn blank(name: &str) -> std::fs::File {
        let path = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp").join(name);
        std::fs::write(&path, vec![0xE5; 1760 * HARD_DISK_SECTOR]).unwrap();
        OpenOptions::new().read(true).write(true).open(path).unwrap()
    }

    #[test]
    fn amiga_resends_the_kept_response_for_a_retransmission() {
        let (mut port, s) = timed("amiga-kept.img", |_| {}, |_| vec![]);
        assert_eq!(exchange(&mut port, &hello(0xFFFF), WAIT), [(HELLO | RESPONSE, 0xFFFF, OK)]);
        let write = rw(WRITE, 0, 0, 1, 5, &[0x11; HARD_DISK_SECTOR]);
        assert_eq!(exchange(&mut port, &write, WAIT), [(WRITE | RESPONSE, 0, OK)]);
        std::fs::write(&s.image, vec![0u8; 2048 * HARD_DISK_SECTOR]).unwrap();
        assert_eq!(exchange(&mut port, &write, WAIT), [(WRITE | RESPONSE, 0, OK)]);
        assert_eq!(file_sectors(&s, 5, 1), [0; HARD_DISK_SECTOR], "not executed again");
        // Any request with the kept SEQ gets the kept response.
        let nop = frame::encode(NOP, 0, 0, &[]);
        assert_eq!(exchange(&mut port, &nop, WAIT), [(WRITE | RESPONSE, 0, OK)]);
        // HELLO is executed, and the session it opens clears the kept SEQ.
        assert_eq!(exchange(&mut port, &hello(0), WAIT), [(HELLO | RESPONSE, 0, OK)]);
        assert_eq!(exchange(&mut port, &write, WAIT), [(WRITE | RESPONSE, 0, OK)]);
        assert_eq!(file_sectors(&s, 5, 1), [0x11; HARD_DISK_SECTOR]);
    }

    #[test]
    fn amiga_test_patterns_on_an_ata_disk() {
        let (mut port, s) = timed("amiga-pattern.img", |_| {}, |_| vec![]);
        let mut check = checker(&mut port);
        check(hello(1), OK);
        check(pattern(WRITE_TEST_PATTERN, 2, 0, RANDOM, 40, 100, 77), OK);
        assert_eq!(file_sectors(&s, 100, 40), sim::random_pattern(77, 0, 40 * HARD_DISK_SECTOR));
        drop(check);
        let f = OpenOptions::new().write(true).open(&s.image).unwrap();
        std::os::unix::fs::FileExt::write_all_at(&f, &[0xEE], 133 * 512 + 9).unwrap();
        let req = pattern(VERIFY_TEST_PATTERN, 3, 0, RANDOM, 40, 100, 77);
        let r = frames(&mut port, &req, WAIT);
        let (h, payload) = &r[0];
        assert_eq!((h.message_type, h.status, h.len), (VERIFY_TEST_PATTERN | RESPONSE, OK, 4 + 2 * 8));
        let track = Track::new(0, None, 40, HARD_DISK_SECTOR);
        let b = bitmap_len(40);
        let v = Verified {
            unreadable: set_sectors(&payload[4..], &track),
            differs: set_sectors(&payload[4 + b..], &track),
            retries: retries(payload),
        };
        assert!(v.unreadable.is_empty());
        assert_eq!(v.differs, [33]);
    }

    /// A SUSPEND that leaves the Disk Manager ROM in command-response mode.
    fn suspend_request(cmd_resp: u8) -> Suspend {
        Suspend {
            cmd_resp,
            ram_slot: 0,
            offset: 0x100,
            resume_value: b"RESUME".to_vec(),
            reboot_value: b"REBOOT".to_vec(),
            restore: vec![0; 6],
        }
    }

    fn connection(name: &str, script: impl FnMut(&Request) -> Vec<Action> + Send + 'static) -> (Connection, Setup) {
        let (port, s) = timed(name, |_| {}, script);
        let c = Connection::on(port);
        assert_eq!(c.hello().unwrap(), Hello::Opened);
        (c, s)
    }

    #[test]
    fn suspend_then_resume_over_the_pipes() {
        let (c, s) = connection("suspend.img", |_| vec![]);
        let b = c.drive("hd0").unwrap();
        assert_eq!(c.suspend(&suspend_request(STAY_IN_CMD_RESP)).unwrap(), Suspended::Yes);
        assert!(b.ended().reason().is_some(), "SUSPEND closes the session");
        thread::sleep(Duration::from_millis(1200));
        assert_eq!(types(&s).last(), Some(&SUSPEND), "no NOP in suspend mode");
        assert_eq!(c.hello().unwrap(), Hello::Suspended);
        c.resume().unwrap();
        let mut b = c.drive("hd0").unwrap();
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        b.read(0, &mut buf).unwrap();
        let t = types(&s);
        let at = t.iter().position(|&m| m == SUSPEND).unwrap();
        assert_eq!(
            t[at..],
            [SUSPEND, HELLO, RESUME, HELLO, GET_CAPABILITIES, HELLO, GET_CAPABILITIES, LIST_DRIVES, LIST_DRIVES, IDENTIFY, READ]
        );
    }

    /// A Disk Manager ROM that starts again on RESUME is silent for longer than
    /// one request's retransmissions take.
    #[test]
    fn a_resume_that_starts_the_rom_again() {
        let time = T_RESP_SHORT * (MAX_RETRANSMITS + 2);
        thread::scope(|s| {
            for (name, keeps_input) in [("restart-lost.img", false), ("restart-kept.img", true)] {
                s.spawn(move || {
                    let restart = sim::Restart { time, keeps_input };
                    let (port, s) = timed(name, |c| c.restart = Some(restart), |_| vec![]);
                    let c = Connection::on(port);
                    assert_eq!(c.hello().unwrap(), Hello::Opened);
                    assert_eq!(c.suspend(&suspend_request(STAY_IN_CMD_RESP)).unwrap(), Suspended::Yes);
                    let start = Instant::now();
                    c.resume().unwrap();
                    assert!(start.elapsed() >= time);
                    let mut b = c.drive("hd0").unwrap();
                    for lba in 0..4 {
                        let mut buf = vec![0u8; HARD_DISK_SECTOR];
                        b.read(lba, &mut buf).unwrap();
                        assert_eq!(buf, file_sectors(&s, lba as usize, 1));
                    }
                    // Each HELLO sent while it started is answered, if it was kept.
                    let t = types(&s);
                    let resumed = t.iter().position(|&m| m == RESUME).unwrap();
                    let hellos = t[resumed + 1..].iter().take_while(|&&m| m == HELLO).count();
                    assert_eq!(hellos > 1, keeps_input, "{t:?}");
                });
            }
        });
    }

    /// The instruction location can end where the back-channel region starts.
    #[test]
    fn suspend_up_to_the_back_channel_region() {
        let (c, _) = connection("suspend-top.img", |_| vec![]);
        let mut s = suspend_request(STAY_IN_CMD_RESP);
        s.offset = sim::ROM_SIZE - sim::RBCP_REGIONS - s.resume_value.len() as u32;
        assert_eq!(c.suspend(&s).unwrap(), Suspended::Yes);
    }

    #[test]
    fn a_session_with_a_suspended_amiga_fails() {
        let (c, _) = connection("suspend-session.img", |_| vec![]);
        assert_eq!(c.suspend(&suspend_request(STAY_IN_CMD_RESP)).unwrap(), Suspended::Yes);
        assert_eq!(
            c.session().unwrap_err().to_string(),
            "Failed to connect to the Disk Manager ROM: suspended\nReset the Amiga."
        );
    }

    #[test]
    fn suspend_then_reboot_over_the_pipes() {
        let (c, _) = connection("suspend-reboot.img", |_| vec![]);
        assert_eq!(c.suspend(&suspend_request(STAY_IN_CMD_RESP)).unwrap(), Suspended::Yes);
        c.reboot().unwrap();
        assert_eq!(c.hello().unwrap(), Hello::Opened);
    }

    #[test]
    fn resume_outside_suspend_mode_fails() {
        let (c, _) = connection("resume-not.img", |_| vec![]);
        assert_eq!(c.resume().unwrap_err().to_string(), "Disk Manager protocol error: RESUME rejected with NOT_SUSPENDED");
        assert_eq!(c.reboot().unwrap_err().to_string(), "Disk Manager protocol error: REBOOT rejected with NOT_SUSPENDED");
    }

    #[test]
    fn a_bad_suspend_leaves_the_session_open() {
        let (c, _) = connection("suspend-bad.img", |_| vec![]);
        let mut b = c.drive("hd0").unwrap();
        let mut s = suspend_request(STAY_IN_CMD_RESP);
        s.reboot_value = s.resume_value.clone();
        assert_eq!(c.suspend(&s).unwrap_err().to_string(), "Disk Manager protocol error: SUSPEND rejected with BAD_REQUEST");
        s = suspend_request(STAY_IN_CMD_RESP);
        s.restore = vec![0; 2];
        assert_eq!(c.suspend(&s).unwrap_err().to_string(), "Disk Manager protocol error: SUSPEND rejected with BAD_REQUEST");
        s = suspend_request(STAY_IN_CMD_RESP);
        s.offset = sim::ROM_SIZE - 5;
        assert_eq!(c.suspend(&s).unwrap_err().to_string(), "Disk Manager protocol error: SUSPEND rejected with BAD_REQUEST");
        s = suspend_request(STAY_IN_CMD_RESP);
        s.ram_slot = 0xAA;
        assert_eq!(c.suspend(&s).unwrap_err().to_string(), "Disk Manager protocol error: SUSPEND rejected with BAD_REQUEST");
        // The instruction location's last byte in the back-channel region.
        s = suspend_request(STAY_IN_CMD_RESP);
        s.offset = sim::ROM_SIZE - sim::RBCP_REGIONS - s.resume_value.len() as u32 + 1;
        assert_eq!(c.suspend(&s).unwrap_err().to_string(), "Disk Manager protocol error: SUSPEND rejected with BAD_REQUEST");
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        b.read(0, &mut buf).unwrap();
    }

    /// A SUSPEND payload whose byte fields contain the bytes in `fields`, each
    /// LENGTH the length of its bytes.
    fn suspend_fields(fields: [&[u8]; 3]) -> Vec<u8> {
        let mut p = vec![LEAVE_CMD_RESP, 0, 0, 0, 0, 0, 1, 0];
        for f in fields {
            p.extend_from_slice(&(f.len() as u16).to_be_bytes());
            p.extend_from_slice(&[0, 0]);
            p.extend_from_slice(f);
            p.resize(p.len().next_multiple_of(4), 0);
        }
        p
    }

    #[test]
    fn amiga_walks_suspend_fields_by_their_own_lengths() {
        let (mut port, _) = timed("amiga-suspend-fields.img", |_| {}, |_| vec![]);
        let mut check = checker(&mut port);
        check(hello(1), OK);
        let good = suspend_fields([b"RESUME", b"REBOOT", b"OLDOLD"]);
        for (seq, n) in [(2, 8), (3, 16), (4, good.len() - 4)] {
            check(frame::encode(SUSPEND, seq, 0, &good[..n]), BAD_REQUEST);
        }
        // REBOOT_VALUE longer than RESUME_VALUE, with RESTORE after it.
        check(frame::encode(SUSPEND, 5, 0, &suspend_fields([b"RES", b"REBOOTXX", b""])), BAD_REQUEST);
        // The same with RESTORE's BYTES cut short.
        let p = suspend_fields([b"RES", b"REBOOTXX", b"OLD"]);
        check(frame::encode(SUSPEND, 6, 0, &p[..p.len() - 4]), BAD_REQUEST);
        check(frame::encode(SUSPEND, 7, 0, &good), OK);
    }

    #[test]
    fn a_retransmitted_suspend_gets_the_kept_response() {
        let (c, s) = connection("suspend-kept.img", first(SUSPEND, Action::Truncate(10)));
        assert_eq!(c.suspend(&suspend_request(STAY_IN_CMD_RESP)).unwrap(), Suspended::Yes);
        assert_eq!(count(&s, SUSPEND), 2);
        assert_eq!(c.hello().unwrap(), Hello::Suspended);
    }

    #[test]
    fn suspend_leaving_command_response_mode() {
        let (c, s) = connection("suspend-leave.img", |_| vec![]);
        assert_eq!(c.suspend(&suspend_request(LEAVE_CMD_RESP)).unwrap(), Suspended::Yes);
        let n = types(&s).len();
        let mut port = c.link.lock().unwrap().port.as_ref().unwrap().try_clone().unwrap();
        assert!(exchange(&mut port, &hello(7), WAIT).is_empty(), "the pipes aren't read");
        assert_eq!(types(&s).len(), n);
    }

    #[test]
    fn suspend_without_a_response_then_hello_without_one() {
        let (c, s) = connection("suspend-lost.img", every(SUSPEND, Action::NoResponse));
        assert_eq!(c.suspend(&suspend_request(LEAVE_CMD_RESP)).unwrap(), Suspended::Yes);
        // The first SUSPEND was executed. The Disk Manager ROM read nothing
        // after it.
        assert_eq!(count(&s, SUSPEND), 1);
    }

    #[test]
    fn suspend_not_executed_is_found_by_hello() {
        let (c, s) = connection("suspend-ignored.img", every(SUSPEND, Action::Ignore));
        let t = Instant::now();
        assert_eq!(c.suspend(&suspend_request(LEAVE_CMD_RESP_RESTORE)).unwrap(), Suspended::NotExecuted);
        assert!(t.elapsed() >= T_RESP_SHORT * (1 + MAX_RETRANSMITS));
        assert_eq!(count(&s, SUSPEND), 1 + MAX_RETRANSMITS as usize);
        let mut b = c.drive("hd0").unwrap();
        let mut buf = vec![0u8; HARD_DISK_SECTOR];
        b.read(0, &mut buf).unwrap();
    }

    #[test]
    fn suspend_staying_in_command_response_mode_without_a_response_fails() {
        let (c, s) = connection("suspend-stay-lost.img", every(SUSPEND, Action::Ignore));
        assert_eq!(c.suspend(&suspend_request(STAY_IN_CMD_RESP)).unwrap_err().kind(), io::ErrorKind::NotConnected);
        assert_eq!(types(&s).last(), Some(&SUSPEND), "no HELLO");
    }

    /// The client writes a request once the port's output queue is empty, so a
    /// WRITE larger than channel 1 is complete only as fast as the Disk Manager
    /// ROM reads it.
    #[test]
    fn request_not_sent_within_t_send_is_retransmitted() {
        let (result, took, s) = write_to_deaf_amiga("deaf.img", Duration::from_millis(1500));
        result.unwrap();
        assert!(took >= t_send(16 + HARD_DISK_SECTOR), "{took:?}");
        assert_eq!(file_sectors(&s, 5, 1), [0x5A; HARD_DISK_SECTOR]);
        let writes: Vec<_> = s
            .seen
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r.0 == WRITE)
            .copied()
            .collect();
        assert_eq!(writes.len(), 2);
        assert_eq!(writes[0], writes[1], "a retransmission repeats SEQ");
    }

    /// The Disk Manager ROM stops reading for `deaf` after IDENTIFY. The test
    /// then writes one sector.
    fn write_to_deaf_amiga(name: &str, deaf: Duration) -> (io::Result<()>, Duration, Setup) {
        let (mut b, s) = start(name, every(IDENTIFY, Action::Deaf(deaf)));
        let t = Instant::now();
        let result = b.write(5, &[0x5A; HARD_DISK_SECTOR]);
        (result, t.elapsed(), s)
    }

    #[test]
    fn session_ends_when_requests_are_never_sent() {
        let (result, took, _) = write_to_deaf_amiga("deaf-end.img", Duration::from_secs(10));
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::NotConnected);
        let t = t_send(16 + HARD_DISK_SECTOR) * (1 + MAX_RETRANSMITS);
        assert!(took >= t && took < t + Duration::from_secs(1), "{took:?}");
    }

    #[test]
    fn largest_write_is_sent_at_amiga_rate() {
        let (port, s) = timed(
            "bigwrite.img",
            |c| c.rx_byte = Duration::from_micros(80),
            |_| vec![],
        );
        let mut b = PipeBackend::start(port, "hd0").unwrap();
        let data: Vec<u8> = (0..127 * HARD_DISK_SECTOR).map(|i| (i * 7) as u8).collect();
        let t = Instant::now();
        b.write(1000, &data).unwrap();
        let took = t.elapsed();
        assert!(
            took >= Duration::from_micros(80 * data.len() as u64),
            "{took:?}"
        );
        assert_eq!(file_sectors(&s, 1000, 127), data);
        assert_eq!(count(&s, WRITE), 1);
    }
}

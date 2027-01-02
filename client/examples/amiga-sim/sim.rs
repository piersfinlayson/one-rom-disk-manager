//! The Disk Manager ROM of PROTOCOL.md, serving disk image files as the IDE
//! drives, ADF files as the floppy drives and D64 files as Commodore drives.
//!
//! The framing here is written separately from the client's own so a fault in
//! one isn't repeated in the other.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::io;
use std::os::unix::fs::FileExt;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
#[cfg(not(test))]
use std::{thread, time::Instant};

use crc::{CRC_16_IBM_3740, CRC_32_ISO_HDLC, Crc};

use crate::codes::*;

#[path = "cbm.rs"]
pub mod cbm;

#[path = "apple.rs"]
pub mod apple;

#[cfg(test)]
#[path = "clock.rs"]
pub mod clock;

use apple::{Blocks, DiskIIs};
use cbm::Cbm;
#[cfg(test)]
use clock::{Instant, thread};

const HCRC: Crc<u16> = Crc::<u16>::new(&CRC_16_IBM_3740);
const PCRC: Crc<u32> = Crc::<u32>::new(&CRC_32_ISO_HDLC);

const HEADER: usize = 16;

/// Sectors a track on a DD floppy disk.
const FLOPPY_SPT: u32 = 11;
/// Tracks on a floppy disk, 80 cylinders of 2 heads.
const FLOPPY_TRACKS: u32 = 160;

const MAX_COUNT: u32 = 65536;

const SECTOR: usize = 512;
const T_IDLE: Duration = Duration::from_secs(1);
const T_STALL: Duration = Duration::from_secs(1);
/// The session closes when nothing arrives for this long after a response or
/// the last byte received.
pub const T_SESSION: Duration = Duration::from_secs(30);
/// Interval of the media change check and of PROGRESS.
pub const POLL: Duration = Duration::from_secs(2);
/// How long a C64 or VIC-20 waits for a drive that doesn't answer, and how long SUSPEND
/// waits for each drive it has listed. SUSPEND doesn't send PROGRESS.
pub const WAIT_LIMIT: Duration = Duration::from_secs(30);
pub const RELEASE_LIMIT: Duration = Duration::from_secs(2);
/// The size of the Disk Manager ROM, for SUSPEND's OFFSET.
pub const ROM_SIZE: u32 = 256 * 1024;
/// Bytes at the end of the Disk Manager ROM in its back-channel region and
/// command page. See rbcp_config.s.
pub const RBCP_REGIONS: u32 = 1024;
/// The same for a C64 or VIC-20, whose ROM has them at its start.
pub const CBM_ROM_SIZE: u32 = 8 * 1024;
pub const CBM_RBCP_REGIONS: u32 = 0x300;

/// The simulated Disk Manager ROM's handling of one intact request, as returned
/// by `Config::script`.
#[derive(Clone, Debug)]
pub enum Action {
    /// Resets before executing the request.
    Reset,
    /// Doesn't execute the request or respond.
    Ignore,
    /// Executes the request without responding.
    NoResponse,
    /// Responds with this status instead of executing the request.
    Status(u8),
    /// Inverts this byte of the response.
    Corrupt(usize),
    /// Leaves out this byte of the response.
    Drop(usize),
    /// Sends only this many bytes of the response.
    Truncate(usize),
    /// Inserts log text before this byte of the response.
    Log(usize, String),
    /// Runs the command this long before executing it, with PROGRESS during a
    /// session.
    Delay(Duration),
    /// Sends these bytes before the response.
    Raw(Vec<u8>),
    /// Stops reading from the client for this long after responding.
    Deaf(Duration),
    /// Stops the simulator, closing its end of the port.
    Exit,
}

/// An intact request, as passed to `Config::script`.
pub struct Request {
    /// Count of intact requests received, from 0.
    pub index: u64,
    pub message_type: u8,
    pub seq: u16,
    pub payload: Vec<u8>,
}

pub type Script = Box<dyn FnMut(&Request) -> Vec<Action> + Send>;

#[derive(Default)]
pub struct Floppy {
    /// The ADF file in the drive, or None for no disk.
    pub disk: Option<File>,
    pub write_protected: bool,
    /// The media changed flag. Set when a disk is put in or taken out,
    /// cleared by HELLO and by the command that reports it.
    pub changed: bool,
    /// Set with `changed`, cleared by HELLO and when MEDIA_CHANGED is sent.
    pub notify: bool,
    /// Sectors that fail to read.
    pub bad_read: BTreeSet<u32>,
    /// Tracks that fail to write.
    pub bad_write: BTreeSet<u32>,
    /// Sectors whose data are inverted when written, so a read returns
    /// different data.
    pub flip: BTreeSet<u32>,
    /// Tracks a VERIFY_TEST_PATTERN reads only after this many retries.
    pub weak: BTreeMap<u32, u8>,
}

impl Floppy {
    /// Puts a disk in, or takes it out with None.
    pub fn insert(&mut self, disk: Option<File>) {
        self.disk = disk;
        self.changed = true;
        self.notify = true;
    }
}

pub type Floppies = Arc<Mutex<[Option<Floppy>; 4]>>;

/// Drives with device numbers from 8.
pub type Commodores = Arc<Mutex<[Option<Cbm>; 4]>>;

const FIRST_DEVICE: usize = 8;

pub struct Config {
    /// HD0 and HD1, the IDE master and slave.
    pub drives: [Option<File>; 2],
    /// DF0 to DF3.
    pub floppies: Floppies,
    /// Devices 8 to 11.
    pub commodores: Commodores,
    /// S6D1 and S6D2, and S7D1.
    pub disk_iis: DiskIIs,
    pub block: Blocks,
    pub version: [u8; 2],
    pub machine: &'static str,
    pub max_data: usize,
    /// Most entries in a LIST_DRIVES response.
    pub max_entries: usize,
    /// Time to send one byte to the client.
    pub tx_byte: Duration,
    /// Time to receive one byte from the client.
    pub rx_byte: Duration,
    /// Chances in a million, for each byte sent, that the byte is dropped,
    /// that it is inverted and that a line of log text is sent before it.
    pub drop_ppm: u32,
    pub corrupt_ppm: u32,
    pub log_ppm: u32,
    pub seed: u64,
    pub script: Option<Script>,
    /// Set to reset the Amiga. Cleared once it has reset.
    pub reset: Arc<AtomicBool>,
    /// Displays each request and fault on stderr.
    pub verbose: bool,
    pub t_session: Duration,
    pub poll: Duration,
    /// WAIT_LIMIT, or a shorter one in a test.
    pub wait_limit: Duration,
    /// TYPE of the IDE drives in LIST_DRIVES and IDENTIFY.
    pub ide_type: u8,
    /// ADDRESSING of the IDE drives in LIST_DRIVES.
    pub ide_addressing: u8,
    /// SLOW_REASON of the Commodore drives in IDENTIFY.
    pub slow_reason: u8,
    /// How the Disk Manager ROM starts again on RESUME. None for one that
    /// continues from where it was.
    pub restart: Option<Restart>,
}

#[derive(Clone, Copy)]
pub struct Restart {
    pub time: Duration,
    /// Whether what arrives in that time is answered afterwards. Otherwise it is
    /// lost.
    pub keeps_input: bool,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            drives: [None, None],
            floppies: Arc::default(),
            commodores: Arc::default(),
            disk_iis: Arc::default(),
            block: Arc::default(),
            version: [1, 0],
            machine: "Amiga",
            max_data: 127 * SECTOR,
            max_entries: 255,
            tx_byte: Duration::ZERO,
            rx_byte: Duration::ZERO,
            drop_ppm: 0,
            corrupt_ppm: 0,
            log_ppm: 0,
            seed: 1,
            script: None,
            reset: Arc::default(),
            verbose: false,
            t_session: T_SESSION,
            poll: POLL,
            wait_limit: WAIT_LIMIT,
            ide_type: ATA_DISK,
            ide_addressing: BY_LBA,
            slow_reason: 0,
            restart: None,
        }
    }
}

/// A drive, by its place in `Config`.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Dev {
    Ide(usize),
    Floppy(usize),
    Commodore(usize),
    DiskII(usize),
    Block,
}

/// A response the Disk Manager ROM keeps for a retransmission.
struct Kept {
    seq: u16,
    message_type: u8,
    status: u8,
    data: Vec<u8>,
}

/// How long a test's client has had the port closed when the simulator ends.
const TEST_OVER: Duration = Duration::from_secs(1);

pub struct Amiga<P> {
    port: P,
    exit: bool,
    cfg: Config,
    /// How many drives were found when the Disk Manager ROM started or by the last LIST_DRIVES.
    detected: usize,
    session: bool,
    /// CMD_RESP of the SUSPEND that put the Disk Manager ROM in suspend mode.
    suspended: Option<u8>,
    kept: Option<Kept>,
    /// SEQ of the last request received, for notifications.
    last_seq: u16,
    /// When the last response was sent or the last byte received.
    quiet_since: Instant,
    last_poll: Instant,
    rx: Vec<u8>,
    last_rx: Instant,
    /// Bytes still to discard without searching them.
    skip: usize,
    /// When to start reading again after `Action::Deaf`.
    deaf_until: Option<Instant>,
    /// When the Disk Manager ROM has started again after RESUME, for one that
    /// loses what arrives before then.
    restarted: Option<Instant>,
    requests: u64,
    rng: u64,
}

/// True with a chance of `n` in a million.
fn ppm(rng: &mut u64, n: u32) -> bool {
    *rng ^= *rng << 13;
    *rng ^= *rng >> 7;
    *rng ^= *rng << 17;
    n > 0 && (*rng % 1_000_000) < n as u64
}

pub fn encode(message_type: u8, seq: u16, status: u8, payload: &[u8]) -> Vec<u8> {
    let mut f = vec![0xA5, message_type];
    f.extend_from_slice(&seq.to_be_bytes());
    f.extend_from_slice(&[status, 0]);
    f.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    f.extend_from_slice(&[0; 6]);
    let hcrc = HCRC.checksum(&f);
    f.extend_from_slice(&hcrc.to_be_bytes());
    if !payload.is_empty() {
        f.extend_from_slice(payload);
        f.extend_from_slice(&PCRC.checksum(payload).to_be_bytes());
    }
    f
}

fn u16_at(p: &[u8], at: usize) -> u16 {
    u16::from_be_bytes([p[at], p[at + 1]])
}

fn u32_at(p: &[u8], at: usize) -> u32 {
    u32::from_be_bytes(p[at..at + 4].try_into().unwrap())
}

fn u64_at(p: &[u8], at: usize) -> u64 {
    u64::from_be_bytes(p[at..at + 8].try_into().unwrap())
}

/// Whether MESSAGE_TYPE is a request's. A frame of any other type has no
/// response.
fn is_request(message_type: u8) -> bool {
    (0x01..=0x7E).contains(&message_type)
}

fn round4(n: usize) -> usize {
    n.next_multiple_of(4)
}

/// The payload of a drive failure response, for the source of a copy.
fn failure(ata: [u8; 3], done: u32, retries: u8, message: &str, start: Instant) -> Vec<u8> {
    let mut d = vec![ata[0], ata[1], ata[2], 0];
    d.extend_from_slice(&(done as u16).to_be_bytes());
    let ms = start.elapsed().as_millis().min(65535) as u16;
    d.extend_from_slice(&ms.to_be_bytes());
    d.extend_from_slice(&(retries as u16).to_be_bytes());
    d.extend_from_slice(&(message.len() as u16).to_be_bytes());
    d.extend_from_slice(message.as_bytes());
    d.resize(round4(d.len()), 0);
    d
}

/// The retries of a floppy track that never reads, and of one whose write
/// never completes.
const READ_RETRIES: u8 = 4;
const WRITE_RETRIES: u8 = 1;

/// The start of a response whose fields are a reserved word and RETRIES.
fn with_retries(retries: u8) -> Vec<u8> {
    vec![0, 0, 0, retries]
}

fn bitmap(count: u32, sectors: &[u32]) -> Vec<u8> {
    let mut b = vec![0u8; round4((count as usize).div_ceil(8))];
    for &n in sectors {
        set_bit(&mut b, n as usize);
    }
    b
}

/// The sector range at the start of a request.
struct Range {
    size: usize,
    count: u32,
    lba: u64,
    track: u16,
    side: u8,
    drive_number: u8,
    sector: u16,
}

fn range(p: &[u8]) -> Range {
    let a = &p[8..16];
    Range {
        size: u16_at(p, 2) as usize,
        count: u32_at(p, 4),
        lba: u64_at(a, 0),
        track: u16_at(a, 0),
        side: a[2],
        drive_number: a[3],
        sector: u16_at(a, 4),
    }
}

/// The sectors a request covers, for PROGRESS.
fn total(message_type: u8, p: &[u8]) -> u32 {
    match message_type {
        READ | WRITE | READ_SET | WRITE_SET | WRITE_TEST_PATTERN | VERIFY_TEST_PATTERN | FORMAT_TRACK | COPY_TRACK if p.len() >= 8 => u32_at(p, 4),
        _ => 0,
    }
}

impl<P: serialport::SerialPort> Amiga<P> {
    pub fn new(port: P, cfg: Config) -> Self {
        let rng = cfg.seed | 1;
        let commodores = cfg.commodores.lock().unwrap();
        let hung = commodores.iter().flatten().any(|d| d.hangs_after == Some(0));
        let detected = if hung { 0 } else { commodores.iter().flatten().count() };
        drop(commodores);
        Self {
            port,
            exit: false,
            cfg,
            detected,
            session: false,
            suspended: None,
            kept: None,
            last_seq: 0,
            quiet_since: Instant::now(),
            last_poll: Instant::now(),
            rx: Vec::new(),
            last_rx: Instant::now(),
            skip: 0,
            deaf_until: None,
            restarted: None,
            requests: 0,
            rng,
        }
    }

    fn log(&self, what: impl FnOnce() -> String) {
        if self.cfg.verbose {
            eprintln!("amiga-sim: {}", what());
        }
    }

    /// Whether the Disk Manager ROM reads the pipes. In suspend mode it doesn't
    /// once it has left command-response mode.
    fn reading(&self) -> bool {
        self.suspended.is_none_or(|c| c == STAY_IN_CMD_RESP)
    }

    /// Serves requests until the port fails or `Action::Exit`. In a test it also ends once the
    /// client has closed the port, because macOS has only 511 pseudo-terminals.
    pub fn run(&mut self) -> io::Result<()> {
        self.send_raw(b"One ROM Amiga simulator\r\n");
        let mut buf = vec![0u8; 256];
        let mut closed_since: Option<Instant> = None;
        loop {
            if self.cfg.reset.swap(false, Ordering::SeqCst) {
                self.reset();
            }
            if let Some(t) = self.deaf_until {
                if Instant::now() < t {
                    thread::sleep(Duration::from_millis(10));
                    continue;
                }
                self.deaf_until = None;
            }
            self.port.set_timeout(Duration::from_millis(50))?;
            let read = self.port.read(&mut buf);
            let is_closed = match &read {
                Ok(n) => *n == 0,
                Err(e) => e.kind() == io::ErrorKind::BrokenPipe,
            };
            if !is_closed {
                closed_since = None;
            } else if cfg!(test) && closed_since.get_or_insert_with(Instant::now).elapsed() > TEST_OVER {
                return Ok(());
            }
            match read {
                Ok(0) => thread::sleep(Duration::from_millis(50)),
                Ok(n) => {
                    self.check_session();
                    self.quiet_since = Instant::now();
                    let lost = self.restarted.is_some_and(|t| Instant::now() < t);
                    if self.reading() && !lost {
                        self.rx.extend_from_slice(&buf[..n]);
                    }
                    self.last_rx = Instant::now();
                    if !self.cfg.rx_byte.is_zero() {
                        thread::sleep(self.cfg.rx_byte * n as u32);
                    }
                }
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::TimedOut | io::ErrorKind::Interrupted
                    ) => {}
                // No client has the port open.
                Err(e) if e.kind() == io::ErrorKind::BrokenPipe => {
                    thread::sleep(Duration::from_millis(50))
                }
                Err(e) => return Err(e),
            }
            self.receive();
            if self.exit {
                return Ok(());
            }
            self.check_session();
            self.check_media();
        }
    }

    /// Closes the session once nothing has been received or sent for
    /// T_SESSION.
    fn check_session(&mut self) {
        if self.session && self.quiet_since.elapsed() >= self.cfg.t_session {
            self.log(|| "session closed after T_SESSION".into());
            self.session = false;
            self.kept = None;
        }
    }

    fn reset(&mut self) {
        self.log(|| "reset".into());
        self.session = false;
        self.suspended = None;
        self.kept = None;
        self.rx.clear();
        self.skip = 0;
        self.send_raw(b"\r\nOne ROM Amiga simulator reset\r\n");
    }

    /// During a session and every `poll`, sends MEDIA_CHANGED for each floppy
    /// drive whose media has changed since the last check.
    fn check_media(&mut self) {
        if !self.session || self.suspended.is_some() || self.last_poll.elapsed() < self.cfg.poll {
            return;
        }
        self.last_poll = Instant::now();
        let devs = self.devs();
        let mut changed = Vec::new();
        for (f, unit) in self.cfg.floppies.lock().unwrap().iter_mut().zip(0..) {
            if let Some(f) = f.as_mut().filter(|f| f.notify) {
                f.notify = false;
                changed.push(devs.iter().position(|&d| d == Dev::Floppy(unit)).unwrap() as u8);
            }
        }
        for handle in changed {
            self.log(|| format!("MEDIA_CHANGED for drive {handle}"));
            self.notify(&[NOTIFY_MEDIA_CHANGED, 0, 0, 0, handle, 0, 0, 0]);
        }
    }

    fn notify(&mut self, payload: &[u8]) {
        let f = encode(NOTIFICATION, self.last_seq, 0, payload);
        self.send_faulty(f);
    }

    /// The drives, in the order of their handles.
    fn devs(&self) -> Vec<Dev> {
        let ide = (0..2).filter(|&i| self.cfg.drives[i].is_some()).map(Dev::Ide);
        let floppies = self.cfg.floppies.lock().unwrap();
        let fl: Vec<Dev> = (0..4).filter(|&i| floppies[i].is_some()).map(Dev::Floppy).collect();
        let commodores = self.cfg.commodores.lock().unwrap();
        let cbm: Vec<Dev> = (0..4).filter(|&i| commodores[i].is_some()).map(Dev::Commodore).collect();
        let disk_iis = self.cfg.disk_iis.lock().unwrap();
        let apple: Vec<Dev> = (0..2).filter(|&i| disk_iis[i].is_some()).map(Dev::DiskII).collect();
        let block = self.cfg.block.lock().unwrap().is_some().then_some(Dev::Block);
        ide.chain(fl).chain(cbm).chain(apple).chain(block).collect()
    }

    /// The requests the Disk Manager ROM supports.
    fn supports(&self, message_type: u8) -> bool {
        match message_type {
            HELLO..=REBOOT if self.cfg.machine == "Amiga" => true,
            HELLO | NOP | BYE | GET_CAPABILITIES | LIST_DRIVES | SUSPEND | RESUME | REBOOT => true,
            _ => self.devs().iter().any(|&d| self.drive_supports(d, message_type)),
        }
    }

    /// Finds and handles every frame in `rx`, following the receiving rules of
    /// PROTOCOL.md.
    fn receive(&mut self) {
        let max_len = 16 + self.cfg.max_data;
        let idle = self.last_rx.elapsed() >= T_IDLE;
        loop {
            if self.exit || !self.reading() {
                self.rx.clear();
                return;
            }
            if self.skip > 0 {
                let n = self.skip.min(self.rx.len());
                self.rx.drain(..n);
                self.skip -= n;
                if self.skip > 0 {
                    if idle {
                        self.skip = 0;
                    }
                    return;
                }
            }
            let Some(start) = self.rx.iter().position(|&b| b == 0xA5) else {
                self.rx.clear();
                return;
            };
            self.rx.drain(..start);
            if self.rx.len() < HEADER {
                if idle {
                    self.log(|| "partial header dropped after T_IDLE".into());
                    self.rx.remove(0);
                    continue;
                }
                return;
            }
            let h = &self.rx[..HEADER];
            let len = u16_at(h, 6) as usize;
            if HCRC.checksum(&h[..14]) != u16_at(h, 14) || !len.is_multiple_of(4) {
                self.rx.remove(0);
                continue;
            }
            let (message_type, seq) = (h[1], u16_at(h, 2));
            // WRITE_SET's set follows MAX_DATA bytes of sectors.
            if len > max_len + if message_type == WRITE_SET { MAX_SET } else { 0 } {
                self.log(|| format!("LEN {len} too large"));
                if is_request(message_type) {
                    self.last_seq = seq;
                    let (status, data) = match self.header_status(message_type) {
                        (OK, _) => (BAD_REQUEST, Vec::new()),
                        r => r,
                    };
                    self.respond_with(message_type, seq, status, &data, &[]);
                    self.keep(seq, message_type, status, data);
                }
                self.rx.drain(..HEADER);
                self.skip = len + 4;
                continue;
            }
            let total = HEADER + len + if len > 0 { 4 } else { 0 };
            if self.rx.len() < total {
                if idle {
                    self.log(|| "partial frame dropped after T_IDLE".into());
                    self.rx.clear();
                }
                return;
            }
            let payload = self.rx[HEADER..HEADER + len].to_vec();
            if len > 0 && PCRC.checksum(&payload).to_be_bytes() != self.rx[HEADER + len..total] {
                self.log(|| format!("bad PCRC on {message_type:#04x} seq {seq:#06x}"));
                if is_request(message_type) {
                    self.respond_with(message_type, seq, BAD_FRAME, &[], &[]);
                }
                self.rx.drain(..total);
                continue;
            }
            self.rx.drain(..total);
            if !is_request(message_type) {
                self.log(|| format!("{message_type:#04x} isn't a request, dropped"));
                continue;
            }
            self.request(message_type, seq, &payload);
        }
    }

    fn keep(&mut self, seq: u16, message_type: u8, status: u8, data: Vec<u8>) {
        self.kept = Some(Kept {
            seq,
            message_type,
            status,
            data,
        });
    }

    fn request(&mut self, message_type: u8, seq: u16, payload: &[u8]) {
        let index = self.requests;
        self.requests += 1;
        let actions = match self.cfg.script.as_mut() {
            Some(script) => script(&Request {
                index,
                message_type,
                seq,
                payload: payload.to_vec(),
            }),
            None => Vec::new(),
        };
        self.log(|| {
            format!(
                "request {index}: {message_type:#04x} seq {seq:#06x} len {} {actions:?}",
                payload.len()
            )
        });
        let mut status = None;
        for a in &actions {
            match a {
                Action::Reset => self.reset(),
                Action::Ignore => return,
                Action::Exit => {
                    self.exit = true;
                    return;
                }
                Action::Status(s) => status = Some(*s),
                _ => {}
            }
        }
        if self.never_returns(message_type, payload) {
            self.log(|| "the code in the card's ROM never returns".into());
            self.deaf_until = Some(Instant::now() + Duration::from_secs(86400));
            return;
        }
        self.last_seq = seq;
        let retransmission = message_type != HELLO && self.kept.as_ref().is_some_and(|k| k.seq == seq);
        let (message_type, status, data) = match status {
            Some(s @ 0x20..=0x2F) => (message_type, s, vec![0; 12]),
            Some(s) => (message_type, s, Vec::new()),
            None if retransmission => {
                self.log(|| "retransmission, sending the kept response".into());
                let k = self.kept.as_ref().unwrap();
                (k.message_type, k.status, k.data.clone())
            }
            None => {
                for a in &actions {
                    if let Action::Delay(d) = a {
                        self.run_for(*d, total(message_type, payload));
                    }
                }
                let session = self.session;
                let (status, data) = match self.hang(message_type, payload) {
                    Some(failure) => failure,
                    None => self.execute(message_type, payload),
                };
                let opened = message_type == HELLO && status == OK;
                if opened || (self.session != session && message_type != SUSPEND) {
                    self.kept = None;
                } else if status != BAD_FRAME {
                    self.keep(seq, message_type, status, data.clone());
                }
                (message_type, status, data)
            }
        };
        // A response lost on the line was still sent.
        self.quiet_since = Instant::now();
        if !actions.iter().any(|a| matches!(a, Action::NoResponse)) {
            self.respond_with(message_type, seq, status, &data, &actions);
        }
        if status == OK && !retransmission {
            self.after(message_type, payload);
        }
        for a in &actions {
            if let Action::Deaf(d) = a {
                self.deaf_until = Some(Instant::now() + *d);
            }
        }
    }

    /// Whether the request is to a block drive whose code never returns. The Disk Manager
    /// ROM then answers nothing until the machine is reset.
    fn never_returns(&self, message_type: u8, p: &[u8]) -> bool {
        let uses = matches!(message_type, IDENTIFY..=FLUSH | WRITE_TEST_PATTERN | VERIFY_TEST_PATTERN);
        if !uses || !p.first().is_some_and(|&h| self.devs().get(h as usize) == Some(&Dev::Block)) {
            return false;
        }
        let mut block = self.cfg.block.lock().unwrap();
        match block.as_mut().and_then(|b| b.hangs_after.as_mut()) {
            Some(0) => true,
            Some(left) => {
                *left -= 1;
                false
            }
            None => false,
        }
    }

    /// Waits for a Commodore drive that has stopped answering, when the request uses
    /// their bus. Returns the failure, or None when the request is to be executed.
    fn hang(&mut self, message_type: u8, p: &[u8]) -> Option<(u8, Vec<u8>)> {
        if self.header_status(message_type).0 != OK {
            return None;
        }
        let devs = self.devs();
        let on_bus = |n: usize| match p.get(n).and_then(|&h| devs.get(h as usize)) {
            Some(Dev::Commodore(unit)) => Some(*unit),
            _ => None,
        };
        let used = match message_type {
            LIST_DRIVES | SUSPEND => vec![],
            IDENTIFY..=FLUSH | FORMAT_TRACK | WRITE_TEST_PATTERN | VERIFY_TEST_PATTERN | DRIVE_COMMAND | READ_SET | WRITE_SET => vec![on_bus(0)?],
            COPY_TRACK => vec![on_bus(0)?, on_bus(1)?],
            _ => return None,
        };
        let mut hung = false;
        for (unit, drive) in self.cfg.commodores.lock().unwrap().iter_mut().enumerate() {
            let Some(left) = drive.as_mut().and_then(|d| d.hangs_after.as_mut()) else { continue };
            hung |= *left == 0;
            if used.contains(&unit) {
                *left = left.saturating_sub(1);
            }
        }
        if message_type == LIST_DRIVES && p.first() == Some(&0) {
            self.detected = if hung { 0 } else { devs.len() };
        }
        if !hung {
            return None;
        }
        match message_type {
            // LIST_DRIVES looks for drives only when it starts at handle 0.
            LIST_DRIVES if p.first() != Some(&0) => return Some((OK, vec![])),
            SUSPEND => {
                thread::sleep(RELEASE_LIMIT * self.detected as u32);
                return None;
            }
            _ => {}
        }
        for drive in self.cfg.commodores.lock().unwrap().iter_mut().flatten() {
            drive.waits += (drive.hangs_after == Some(0)) as usize;
        }
        let started = Instant::now();
        self.run_for(self.cfg.wait_limit, total(message_type, p));
        let mut failure = vec![0; 12];
        failure[6..8].copy_from_slice(&(started.elapsed().as_millis() as u16).to_be_bytes());
        Some((DRIVE_TIMEOUT, failure))
    }

    /// Runs a command of `total` sectors for `d`, at an even rate. During a
    /// session PROGRESS is sent every `poll`, the first `poll` after the
    /// command starts.
    fn run_for(&mut self, d: Duration, total: u32) {
        let start = Instant::now();
        let end = start + d;
        loop {
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return;
            }
            if left <= self.cfg.poll || !self.session {
                thread::sleep(left);
                return;
            }
            thread::sleep(self.cfg.poll);
            let done = (total as u128 * start.elapsed().as_nanos() / d.as_nanos()).min(total as u128) as u32;
            let mut p = vec![NOTIFY_PROGRESS, 0, 0, 0];
            p.extend_from_slice(&done.to_be_bytes());
            p.extend_from_slice(&total.to_be_bytes());
            self.notify(&p);
        }
    }

    /// The Disk Manager ROM's actions after the OK response to a suspend mode
    /// request.
    fn after(&mut self, message_type: u8, p: &[u8]) {
        match message_type {
            SUSPEND if self.suspended.is_none() => {
                self.log(|| format!("suspend mode, CMD_RESP {:#04x}", p[0]));
                self.session = false;
                self.suspended = Some(p[0]);
            }
            RESUME if self.suspended.is_some() => {
                self.log(|| "resumed".into());
                self.suspended = None;
                // A C64 or VIC-20 starts again.
                if let Some(r) = self.cfg.restart {
                    self.reset();
                    // One ROM's plugin logs each RBCP reset to the same channel.
                    for _ in 0..3 {
                        self.send_raw(b"RBCP_RESET: state reset, active_slot=0\r\n");
                    }
                    let started = Some(Instant::now() + r.time);
                    if r.keeps_input {
                        self.deaf_until = started;
                    } else {
                        self.restarted = started;
                    }
                }
            }
            REBOOT if self.suspended.is_some() => {
                self.log(|| "reboot".into());
                self.reset();
            }
            _ => {}
        }
    }

    /// The first status that depends only on the request's header, in
    /// PROTOCOL.md's order: UNKNOWN_COMMAND, SUSPENDED, NO_SESSION, then
    /// NOT_SUSPENDED. OK when none applies.
    fn header_status(&self, message_type: u8) -> (u8, Vec<u8>) {
        let status = if !self.supports(message_type) {
            UNKNOWN_COMMAND
        } else if self.suspended.is_some() {
            match message_type {
                HELLO => return (SUSPENDED, self.hello_payload()),
                RESUME | REBOOT | BYE => OK,
                _ => NO_SESSION,
            }
        } else if !self.session {
            match message_type {
                HELLO | BYE => OK,
                _ => NO_SESSION,
            }
        } else if matches!(message_type, RESUME | REBOOT) {
            NOT_SUSPENDED
        } else {
            OK
        };
        (status, Vec::new())
    }

    fn hello_payload(&self) -> Vec<u8> {
        let mut p = vec![self.cfg.version[0], self.cfg.version[1], 0, 0];
        p.extend_from_slice(format!("{:<16}", self.cfg.machine).as_bytes());
        p
    }

    fn execute(&mut self, message_type: u8, p: &[u8]) -> (u8, Vec<u8>) {
        if !self.supports(message_type) {
            return (UNKNOWN_COMMAND, vec![]);
        }
        let short = |len: usize| p.len() < len;
        if self.suspended.is_some() {
            return match message_type {
                HELLO => (SUSPENDED, self.hello_payload()),
                BYE if short(44) => (BAD_REQUEST, vec![]),
                BYE | RESUME | REBOOT => (OK, vec![]),
                _ => (NO_SESSION, vec![]),
            };
        }
        match message_type {
            HELLO if short(4) => return (BAD_REQUEST, vec![]),
            HELLO => {
                let reply = self.hello_payload();
                if p[0] != self.cfg.version[0] {
                    return (BAD_VERSION, reply);
                }
                self.session = true;
                for f in self.cfg.floppies.lock().unwrap().iter_mut().flatten() {
                    f.changed = false;
                    f.notify = false;
                }
                return (OK, reply);
            }
            BYE if short(44) => return (BAD_REQUEST, vec![]),
            BYE => {
                self.log(|| {
                    let message = String::from_utf8_lossy(&p[4..44]);
                    format!("BYE reason {:#04x} message {:?}", p[0], message.trim_end())
                });
                self.session = false;
                return (OK, vec![]);
            }
            _ => {}
        }
        if !self.session {
            return (NO_SESSION, vec![]);
        }
        match message_type {
            RESUME | REBOOT => (NOT_SUSPENDED, vec![]),
            NOP => (OK, vec![]),
            GET_CAPABILITIES => {
                let mut c = vec![0u8; 56];
                for n in (HELLO..=READ_SET).filter(|&n| self.supports(n)) {
                    set_bit(&mut c[..16], n as usize);
                }
                set_bit(&mut c[16..48], NOTIFY_MEDIA_CHANGED as usize);
                set_bit(&mut c[16..48], NOTIFY_PROGRESS as usize);
                c[48..52].copy_from_slice(&MAX_COUNT.to_be_bytes());
                c[52..56].copy_from_slice(&(self.cfg.max_data as u32).to_be_bytes());
                (OK, c)
            }
            LIST_DRIVES if short(4) => (BAD_REQUEST, vec![]),
            LIST_DRIVES => (OK, self.list_drives(p[0])),
            SUSPEND => suspend(p, self.cfg.machine),
            _ => self.drive_command(message_type, p),
        }
    }

    /// The requests a drive supports.
    fn drive_supports(&self, dev: Dev, message_type: u8) -> bool {
        match (dev, message_type) {
            // An Apple II with 16 KB can't have a track in its memory.
            (Dev::DiskII(_), COPY_TRACK) => self.cfg.max_data >= apple::SECTORS as usize * apple::SECTOR,
            (Dev::Commodore(n), FORMAT_TRACK) => {
                self.cfg.commodores.lock().unwrap()[n].as_ref().is_some_and(|d| d.formats_tracks)
            }
            (Dev::Commodore(n), READ_SET) => self.cfg.commodores.lock().unwrap()[n].as_ref().is_some_and(|d| d.read_set),
            (Dev::Commodore(n), WRITE_SET) => self.cfg.commodores.lock().unwrap()[n].as_ref().is_some_and(|d| d.write_set),
            _ => kind_supports(dev, message_type),
        }
    }

    fn list_drives(&self, first: u8) -> Vec<u8> {
        let mut out = Vec::new();
        let devs = self.devs();
        for (handle, &dev) in devs.iter().enumerate().skip(first as usize).take(self.cfg.max_entries) {
            let (kind, name, generator) = match dev {
                Dev::Ide(i) => (self.cfg.ide_type, format!("HD{i}"), RANDOM),
                Dev::Floppy(i) => (FLOPPY_DRIVE, format!("DF{i}"), RANDOM),
                Dev::Commodore(i) => (COMMODORE_DRIVE, (FIRST_DEVICE + i).to_string(), RANDOM_SECTOR),
                Dev::DiskII(i) => (FLOPPY_DRIVE, format!("S6D{}", i + 1), RANDOM_SECTOR),
                Dev::Block => (BLOCK_DRIVE, "S7D1".into(), RANDOM),
            };
            let mut e = vec![0u8; 72];
            e[0..2].copy_from_slice(&72u16.to_be_bytes());
            e[2] = handle as u8;
            e[3] = kind;
            e[4] = match dev {
                Dev::Ide(_) => self.cfg.ide_addressing,
                Dev::Block => BY_LBA,
                _ => BY_TRACK,
            };
            e[8..24].copy_from_slice(format!("{name:<16}").as_bytes());
            for n in (HELLO..=READ_SET).filter(|&n| self.drive_supports(dev, n)) {
                set_bit(&mut e[24..40], n as usize);
            }
            set_bit(&mut e[40..72], generator as usize);
            out.extend_from_slice(&e);
        }
        out
    }

    /// A request about a drive, in a session, in the order PROTOCOL.md checks
    /// it.
    fn drive_command(&mut self, message_type: u8, p: &[u8]) -> (u8, Vec<u8>) {
        let bad = (BAD_REQUEST, vec![]);
        let len_ok = match message_type {
            IDENTIFY | FLUSH => p.len() >= 4,
            READ => p.len() >= 16,
            READ_SET | WRITE_SET => p.len() >= 20,
            FORMAT_TRACK => p.len() >= 20,
            WRITE => p.len() >= 16 && p.len() as u64 >= 16 + u32_at(p, 4) as u64 * u16_at(p, 2) as u64,
            COPY_TRACK => p.len() >= 24,
            DRIVE_COMMAND => p.len() >= 8 && p.len() >= 8 + round4(u16_at(p, 4) as usize),
            _ => p.len() >= 20 && p.len() >= 20 + u16_at(p, 16) as usize && u16_at(p, 16).is_multiple_of(4),
        };
        if !len_ok {
            return bad;
        }
        let devs = self.devs();
        // The payload of a COPY_TRACK status from 0x10 to 0x1F starts with the
        // drive that failed.
        let about = |status: u8, failed: u8| match message_type {
            COPY_TRACK => (status, vec![failed, 0, 0, 0]),
            _ => (status, vec![]),
        };
        let Some(&dev) = devs.get(p[0] as usize) else {
            return about(NO_DRIVE, 0);
        };
        let to = match message_type {
            COPY_TRACK => match devs.get(p[1] as usize) {
                Some(&to) => Some(to),
                None => return about(NO_DRIVE, 1),
            },
            _ => None,
        };
        if !self.drive_supports(dev, message_type) || to.is_some_and(|d| !self.drive_supports(d, message_type)) {
            return (UNSUPPORTED, vec![]);
        }
        let max_data = self.cfg.max_data;
        match (dev, to) {
            (Dev::Floppy(from), Some(Dev::Floppy(to))) => {
                let floppies = self.cfg.floppies.clone();
                copy_track(&mut floppies.lock().unwrap(), [from, to], p)
            }
            (Dev::Commodore(from), Some(Dev::Commodore(to))) => {
                let drives = self.cfg.commodores.clone();
                copy_sectors(&mut drives.lock().unwrap(), [from, to], p)
            }
            (Dev::DiskII(from), Some(Dev::DiskII(to))) => {
                let drives = self.cfg.disk_iis.clone();
                let mut drives = drives.lock().unwrap();
                apple::copy_track(&mut drives, [from, to], p)
            }
            (_, Some(_)) => (UNSUPPORTED, vec![]),
            (Dev::Floppy(unit), None) => {
                let floppies = self.cfg.floppies.clone();
                let mut floppies = floppies.lock().unwrap();
                floppy(floppies[unit].as_mut().expect("listed"), unit, max_data, message_type, p)
            }
            (Dev::Commodore(unit), None) => {
                let drives = self.cfg.commodores.clone();
                let mut drives = drives.lock().unwrap();
                let (status, mut r) = commodore(drives[unit].as_mut().expect("listed"), max_data, message_type, p);
                if message_type == IDENTIFY && status == OK {
                    r[6] = self.cfg.slow_reason;
                }
                (status, r)
            }
            (Dev::DiskII(unit), None) => {
                let drives = self.cfg.disk_iis.clone();
                let mut drives = drives.lock().unwrap();
                drives[unit].as_mut().expect("listed").request(max_data, message_type, p)
            }
            (Dev::Block, None) => {
                let block = self.cfg.block.clone();
                let mut block = block.lock().unwrap();
                block.as_mut().expect("listed").request(max_data, message_type, p)
            }
            (Dev::Ide(i), None) => {
                let file = self.cfg.drives[i].as_ref().expect("listed");
                ide(file, self.cfg.ide_type, max_data, message_type, p)
            }
        }
    }

    fn respond_with(&mut self, message_type: u8, seq: u16, status: u8, data: &[u8], actions: &[Action]) {
        let mut f = encode(message_type | RESPONSE, seq, status, data);
        let mut inserts: Vec<(usize, Vec<u8>)> = Vec::new();
        let mut keep = vec![true; f.len()];
        let mut truncate = f.len();
        for a in actions {
            match a {
                Action::Corrupt(i) if *i < f.len() => f[*i] = !f[*i],
                Action::Drop(i) if *i < f.len() => keep[*i] = false,
                Action::Truncate(n) => truncate = truncate.min(*n),
                Action::Log(i, text) => inserts.push((*i, text.clone().into_bytes())),
                Action::Raw(bytes) => inserts.push((0, bytes.clone())),
                _ => {}
            }
        }
        let mut out = Vec::with_capacity(f.len());
        for (i, &b) in f.iter().enumerate().take(truncate) {
            for (_, text) in inserts.iter().filter(|(at, _)| *at == i) {
                out.extend_from_slice(text);
            }
            if keep[i] {
                out.push(b);
            }
        }
        self.send_faulty(out);
    }

    /// Sends `bytes` with the configured random faults.
    fn send_faulty(&mut self, bytes: Vec<u8>) {
        let mut faulty = Vec::with_capacity(bytes.len());
        for b in bytes {
            if ppm(&mut self.rng, self.cfg.log_ppm) {
                faulty.extend_from_slice(b"\r\nOne ROM log line\r\n");
            }
            if ppm(&mut self.rng, self.cfg.drop_ppm) {
                self.log(|| "byte dropped".into());
                continue;
            }
            if ppm(&mut self.rng, self.cfg.corrupt_ppm) {
                self.log(|| "byte corrupted".into());
                faulty.push(!b);
            } else {
                faulty.push(b);
            }
        }
        self.send_raw(&faulty);
    }

    /// Sends `bytes` at the configured rate. The rest is abandoned after the
    /// client has accepted nothing for T_STALL.
    fn send_raw(&mut self, bytes: &[u8]) {
        let start = Instant::now();
        let _ = self.port.set_timeout(T_STALL);
        for (i, chunk) in bytes.chunks(64).enumerate() {
            if !self.cfg.tx_byte.is_zero() {
                let due = start + self.cfg.tx_byte * (i * 64) as u32;
                thread::sleep(due.saturating_duration_since(Instant::now()));
            }
            if self.port.write_all(chunk).is_err() {
                self.log(|| "response abandoned after T_STALL".into());
                return;
            }
        }
    }
}

/// Checks SUSPEND as PROTOCOL.md defines. The instruction location
/// isn't simulated, so its check of RESUME_VALUE and REBOOT_VALUE against the
/// bytes at the location isn't made.
fn suspend(p: &[u8], machine: &str) -> (u8, Vec<u8>) {
    let bad = (BAD_REQUEST, vec![]);
    // Each byte field starts where the one before it ends, at the length its
    // own LENGTH sets.
    let mut fields = Vec::new();
    let mut at = 8;
    for _ in 0..3 {
        if p.len() < at + 4 {
            return bad;
        }
        let len = u16_at(p, at) as usize;
        if p.len() < at + 4 + round4(len) {
            return bad;
        }
        fields.push(&p[at + 4..at + 4 + len]);
        at += 4 + round4(len);
    }
    let [resume, reboot, restore] = fields[..] else { unreachable!() };
    let offset = u32_at(p, 4) as u64;
    // The image without the command page and the back-channel region, and the
    // longest byte field.
    let (allowed, longest) = match machine {
        "Amiga" => (0..(ROM_SIZE - RBCP_REGIONS) as u64, usize::MAX),
        // One of the images of a II's 2 KB ROM.
        "Apple II" => (0x110..2048, 32),
        // A IIc has one of 16 KB, and a IIe that or two of 8 KB.
        "Apple IIc" => (0x2300..0x4000, 32),
        "Apple IIe" => (0x300..0x4000, 32),
        _ => (CBM_RBCP_REGIONS as u64..CBM_ROM_SIZE as u64, 32),
    };
    if p[0] > LEAVE_CMD_RESP_RESTORE
        || p[1] == 0xAA
        || resume.is_empty()
        || reboot.len() != resume.len()
        || (!restore.is_empty() && restore.len() != resume.len())
        || !allowed.contains(&offset)
        || offset + resume.len() as u64 > allowed.end
        || resume.len() > longest
        || resume == reboot
    {
        return bad;
    }
    (OK, vec![])
}

/// The requests every drive of a kind supports.
fn kind_supports(dev: Dev, message_type: u8) -> bool {
    matches!(
        (dev, message_type),
        (_, IDENTIFY | READ | WRITE | WRITE_TEST_PATTERN | VERIFY_TEST_PATTERN)
            | (Dev::Ide(_) | Dev::Floppy(_), FLUSH)
            | (Dev::Floppy(_) | Dev::DiskII(_), FORMAT_TRACK | COPY_TRACK)
            | (Dev::Commodore(_), DRIVE_COMMAND | COPY_TRACK)
    )
}

/// The most bytes SET has for a Commodore drive, with a bit for each of 256 sectors.
const MAX_SET: usize = 32;

/// The fields of IDENTIFY's response that differ between drives.
struct Identity<'a> {
    kind: u8,
    flags: u8,
    size: usize,
    detects: u8,
    density: u8,
    capacity: u64,
    geometry: (u16, u8, u8),
    text: [&'a str; 3],
    /// Drives in the unit, or 0 for one.
    drives: u8,
}

fn identity(i: Identity) -> Vec<u8> {
    let mut d = vec![0u8; 88];
    d[0] = i.kind;
    d[1] = i.flags;
    d[2..4].copy_from_slice(&(i.size as u16).to_be_bytes());
    d[4] = i.detects;
    d[5] = i.density;
    d[7] = i.drives;
    d[8..16].copy_from_slice(&i.capacity.to_be_bytes());
    d[16..18].copy_from_slice(&i.geometry.0.to_be_bytes());
    d[18] = i.geometry.1;
    d[19] = i.geometry.2;
    for (r, s) in [20..60, 60..80, 80..88].into_iter().zip(i.text) {
        d[r.clone()].fill(b' ');
        d[r.start..r.start + s.len()].copy_from_slice(s.as_bytes());
    }
    d
}

fn sectors_of(file: &File) -> u64 {
    file.metadata().map(|m| m.len()).unwrap_or(0) / SECTOR as u64
}

/// SEED and MASK, from a test pattern request whose GENERATOR the drive
/// supports. None for a request with PARAMS too short or SEED 0.
fn pattern_params(p: &[u8]) -> Option<(u32, u32)> {
    if u16_at(p, 16) < 8 || u32_at(p, 20) == 0 {
        return None;
    }
    Some((u32_at(p, 20), u32_at(p, 24)))
}

/// The most sectors a request can have.
fn max_count(message_type: u8, max_data: usize, size: usize) -> u32 {
    match message_type {
        READ | WRITE => (max_data / size) as u32,
        _ => MAX_COUNT,
    }
}

/// The VERIFY_TEST_PATTERN response for `count` sectors.
fn verify_response(count: u32, retries: u8, unreadable: &[u32], differs: &[u32]) -> Vec<u8> {
    [with_retries(retries), bitmap(count, unreadable), bitmap(count, differs)].concat()
}

/// Executes a drive command, whose LEN and DRIVE are correct, on an IDE drive.
fn ide(file: &File, kind: u8, max_data: usize, message_type: u8, p: &[u8]) -> (u8, Vec<u8>) {
    let start = Instant::now();
    let capacity = sectors_of(file);
    let failed = |command: u8, error: u8| (DRIVE_ERROR, failure([command, 0x51, error], 0, 0, "", start));
    match message_type {
        IDENTIFY => {
            let (heads, spt) = (16u8, 63u8);
            let cyl = (capacity / (heads as u64 * spt as u64)).min(65535) as u16;
            let i = Identity {
                kind,
                flags: PRESENT,
                size: SECTOR,
                detects: PRESENT,
                density: 0,
                capacity,
                geometry: (cyl, heads, spt),
                text: ["amiga-sim disk image", "0001", "1.0"],
            drives: 0,
            };
            return (OK, identity(i));
        }
        FLUSH => {
            return match file.sync_data() {
                Ok(()) => (OK, vec![]),
                Err(_) => failed(0xE7, 0x04),
            };
        }
        _ => {}
    }
    let test = matches!(message_type, WRITE_TEST_PATTERN | VERIFY_TEST_PATTERN);
    if test && p[1] != RANDOM {
        return (UNSUPPORTED, vec![]);
    }
    let params = if test { pattern_params(p) } else { None };
    let r = range(p);
    if (test && params.is_none()) || r.size != SECTOR || r.count == 0 || r.count > max_count(message_type, max_data, SECTOR) {
        return (BAD_REQUEST, vec![]);
    }
    if r.lba.saturating_add(r.count as u64) > capacity {
        return (OUT_OF_RANGE, vec![]);
    }
    let at = r.lba * SECTOR as u64;
    let len = r.count as usize * SECTOR;
    let want = params.map(|(seed, mask)| random_pattern(seed, mask, len));
    match message_type {
        READ => {
            let mut data = vec![0u8; len];
            match file.read_exact_at(&mut data, at) {
                Ok(()) => (OK, data),
                Err(_) => failed(0xC4, 0x40),
            }
        }
        WRITE => match file.write_all_at(&p[16..16 + len], at) {
            Ok(()) => (OK, vec![]),
            Err(_) => failed(0xC5, 0x04),
        },
        WRITE_TEST_PATTERN => match file.write_all_at(&want.unwrap(), at) {
            Ok(()) => (OK, [with_retries(0), bitmap(r.count, &[])].concat()),
            Err(_) => failed(0xC5, 0x04),
        },
        _ => {
            let want = want.unwrap();
            let (mut unreadable, mut differs) = (Vec::new(), Vec::new());
            let mut data = vec![0u8; SECTOR];
            for s in 0..r.count {
                let bytes = s as usize * SECTOR..(s as usize + 1) * SECTOR;
                if file.read_exact_at(&mut data, at + bytes.start as u64).is_err() {
                    unreadable.push(s);
                } else if data[..] != want[bytes] {
                    differs.push(s);
                }
            }
            (OK, verify_response(r.count, 0, &unreadable, &differs))
        }
    }
}

/// The status before a request to a floppy drive that IDENTIFY can also have.
fn media_status(f: &mut Floppy, message_type: u8) -> Option<u8> {
    if message_type != IDENTIFY && f.disk.is_none() {
        return Some(NO_MEDIA);
    }
    if f.changed {
        f.changed = false;
        return Some(MEDIA_CHANGED);
    }
    None
}

/// The first sector of a range on a floppy disk, counted from 0 on the disk, or
/// the status of a range the disk doesn't have.
fn floppy_sector(f: &Floppy, r: &Range, max: u32) -> Result<u32, u8> {
    let spt = f.sectors_per_track();
    if r.size != SECTOR || r.count == 0 || r.count > max {
        return Err(BAD_REQUEST);
    }
    let track = r.track as u32 * 2 + r.side as u32;
    if r.side > 1 || r.drive_number != 0 || track >= FLOPPY_TRACKS || r.sector as u32 + r.count > spt {
        return Err(OUT_OF_RANGE);
    }
    Ok(track * spt + r.sector as u32)
}

/// Executes a drive command, whose LEN and DRIVE are correct, on a floppy
/// drive. The disk is read and written a track at a time as the Disk Manager
/// ROM does.
fn floppy(f: &mut Floppy, unit: usize, max_data: usize, message_type: u8, p: &[u8]) -> (u8, Vec<u8>) {
    let start = Instant::now();
    let test = matches!(message_type, WRITE_TEST_PATTERN | VERIFY_TEST_PATTERN);
    if test && p[1] != RANDOM {
        return (UNSUPPORTED, vec![]);
    }
    if let Some(s) = media_status(f, message_type) {
        return (s, vec![]);
    }
    let spt = f.sectors_per_track();
    match message_type {
        IDENTIFY => {
            let protected = if f.write_protected { PROTECTED } else { 0 };
            let present = if f.disk.is_some() { PRESENT | protected } else { 0 };
            let (density, name) = if spt == 22 { (DENSITY_HD, "HD") } else { (DENSITY_DD, "DD") };
            let i = Identity {
                kind: FLOPPY_DRIVE,
                flags: REMOVABLE | present,
                size: SECTOR,
                detects: PRESENT | PROTECTED | CHANGES,
                density: if f.disk.is_some() { density } else { 0 },
                capacity: 0,
                geometry: (0, 0, 0),
                text: [&format!("DF{unit} 3.5in {name}"), "", ""],
            drives: 0,
            };
            return (OK, identity(i));
        }
        FLUSH => return (OK, vec![]),
        _ => {}
    }
    let params = if test { pattern_params(p) } else { None };
    if test && params.is_none() {
        return (BAD_REQUEST, vec![]);
    }
    let r = range(p);
    if message_type == FORMAT_TRACK && (r.count, r.sector) != (spt, 0) {
        return (BAD_REQUEST, vec![]);
    }
    let first = match floppy_sector(f, &r, max_count(message_type, max_data, SECTOR)) {
        Ok(n) => n,
        Err(s) => return (s, vec![]),
    };
    if matches!(message_type, WRITE | WRITE_TEST_PATTERN | FORMAT_TRACK) && f.write_protected {
        return (WRITE_PROTECTED, vec![]);
    }
    let track = first / spt;
    let len = r.count as usize * SECTOR;
    let want = params.map(|(seed, mask)| random_pattern(seed, mask, len));
    match message_type {
        READ => match f.read(first, r.count) {
            (data, bad) if bad.is_empty() => (OK, data),
            (_, bad) => (TRACK_ERROR, failure([0; 3], bad[0], READ_RETRIES, "", start)),
        },
        WRITE => match f.write(first, &p[16..16 + len]) {
            Ok(()) => (OK, vec![]),
            Err(retries) => (TRACK_ERROR, failure([0; 3], 0, retries, "", start)),
        },
        FORMAT_TRACK => match f.write(first, &vec![0; len]) {
            Ok(()) => (OK, with_retries(0)),
            Err(retries) => (TRACK_ERROR, failure([0; 3], 0, retries, "", start)),
        },
        WRITE_TEST_PATTERN => match f.write(first, &want.unwrap()) {
            Ok(()) => (OK, [with_retries(0), bitmap(r.count, &[])].concat()),
            Err(retries) => (TRACK_ERROR, failure([0; 3], 0, retries, "", start)),
        },
        _ => {
            let want = want.unwrap();
            let (data, unreadable) = f.read(first, r.count);
            let differs: Vec<u32> = (0..r.count)
                .filter(|s| !unreadable.contains(s))
                .filter(|&s| {
                    let bytes = s as usize * SECTOR..(s as usize + 1) * SECTOR;
                    data[bytes.clone()] != want[bytes]
                })
                .collect();
            let retries = if unreadable.is_empty() { f.weak.get(&track).copied().unwrap_or(0) } else { READ_RETRIES };
            (OK, verify_response(r.count, retries, &unreadable, &differs))
        }
    }
}

fn copy_track(floppies: &mut [Option<Floppy>; 4], units: [usize; 2], p: &[u8]) -> (u8, Vec<u8>) {
    let start = Instant::now();
    let ranges = [range(p), range(&[&p[..8], &p[16..24]].concat())];
    let failed = |status: u8, n: usize| (status, vec![n as u8, 0, 0, 0]);
    // Each status is checked for both drives before the next.
    if let Some(n) = units.iter().position(|&u| floppies[u].as_ref().expect("listed").disk.is_none()) {
        return failed(NO_MEDIA, n);
    }
    for (n, &u) in units.iter().enumerate() {
        if let Some(s) = media_status(floppies[u].as_mut().expect("listed"), COPY_TRACK) {
            return failed(s, n);
        }
    }
    let mut first = [0; 2];
    for want in [BAD_REQUEST, OUT_OF_RANGE] {
        for (n, &u) in units.iter().enumerate() {
            match floppy_sector(floppies[u].as_ref().expect("listed"), &ranges[n], MAX_COUNT) {
                Ok(s) => first[n] = s,
                Err(BAD_REQUEST) if want == BAD_REQUEST => return (BAD_REQUEST, vec![]),
                Err(s) if s == want => return failed(s, n),
                Err(_) => {}
            }
        }
    }
    let count = ranges[0].count;
    let (data, unreadable) = floppies[units[0]].as_ref().expect("listed").read(first[0], count);
    let to = floppies[units[1]].as_ref().expect("listed");
    if to.write_protected {
        return failed(WRITE_PROTECTED, 1);
    }
    let retries = if unreadable.is_empty() { 0 } else { READ_RETRIES };
    match to.write(first[1], &data) {
        Ok(()) => (OK, [with_retries(retries), bitmap(count, &unreadable), bitmap(count, &[])].concat()),
        Err(more) => {
            let mut d = failure([0; 3], 0, retries + more, "", start);
            d[3] = 1;
            (TRACK_ERROR, d)
        }
    }
}

impl Floppy {
    fn sectors_per_track(&self) -> u32 {
        sectors_per_track(self.disk.as_ref().map_or(0, sectors_of))
    }

    /// Sectors from `first`, counted from 0 on the disk, and the ones that
    /// can't be read, which are zeros.
    fn read(&self, first: u32, count: u32) -> (Vec<u8>, Vec<u32>) {
        let disk = self.disk.as_ref().expect("checked by the caller");
        let mut data = vec![0u8; count as usize * SECTOR];
        let mut bad = Vec::new();
        for (n, sector) in (0..).zip(data.chunks_mut(SECTOR)) {
            let at = (first + n) as u64 * SECTOR as u64;
            if self.bad_read.contains(&(first + n)) || disk.read_exact_at(sector, at).is_err() {
                bad.push(n);
            }
        }
        (data, bad)
    }

    /// Writes sectors of one track. The rest of the track is read first. A
    /// track that fails to write is left unchanged. An error is the track's
    /// retries.
    fn write(&self, first: u32, data: &[u8]) -> Result<(), u8> {
        let disk = self.disk.as_ref().expect("checked by the caller");
        let spt = self.sectors_per_track();
        let track = first / spt;
        let end = first + (data.len() / SECTOR) as u32;
        let mut kept = (track * spt..first).chain(end..(track + 1) * spt);
        if kept.any(|s| self.bad_read.contains(&s)) {
            return Err(READ_RETRIES);
        }
        if self.bad_write.contains(&track) {
            return Err(WRITE_RETRIES);
        }
        for (s, sector) in (first..).zip(data.chunks(SECTOR)) {
            let mut sector = sector.to_vec();
            if self.flip.contains(&s) {
                sector.iter_mut().for_each(|b| *b = !*b);
            }
            disk.write_all_at(&sector, s as u64 * SECTOR as u64).map_err(|_| 0)?;
        }
        Ok(())
    }
}

/// Executes a drive command, whose LEN and DRIVE are correct, on a Commodore
/// drive.
fn commodore(d: &mut Cbm, max_data: usize, message_type: u8, p: &[u8]) -> (u8, Vec<u8>) {
    let start = Instant::now();
    let error = |done: u32, message: String| (DRIVE_ERROR, failure([0; 3], done, 0, &message, start));
    match message_type {
        IDENTIFY => {
            let i = Identity {
                kind: COMMODORE_DRIVE,
                flags: if matches!(d.model, cbm::D9060 | cbm::D9090) { 0 } else { REMOVABLE },
                size: cbm::SECTOR,
                detects: if d.reports_changes { CHANGES } else { 0 },
                density: 0,
                capacity: 0,
                geometry: (d.cylinders, 0, 0),
                text: [d.model, "", ""],
                drives: if d.second.is_some() { 2 } else { 0 },
            };
            return (OK, identity(i));
        }
        DRIVE_COMMAND => {
            let len = u16_at(p, 4) as usize;
            if len == 0 || len > 255 || u16_at(p, 2) == 0 {
                return (BAD_REQUEST, vec![]);
            }
            let mut reply = d.command(&p[8..8 + len]);
            reply.truncate(256);
            let mut r = (reply.len() as u16).to_be_bytes().to_vec();
            r.extend_from_slice(&[0, 0]);
            r.extend_from_slice(&reply);
            r.resize(round4(r.len()), 0);
            return (OK, r);
        }
        _ => {}
    }
    let test = matches!(message_type, WRITE_TEST_PATTERN | VERIFY_TEST_PATTERN);
    if test && p[1] != RANDOM_SECTOR {
        return (UNSUPPORTED, vec![]);
    }
    let params = if test { pattern_params(p) } else { None };
    let r = range(p);
    // A set's range can have more sectors than a request does.
    let set = matches!(message_type, READ_SET | WRITE_SET);
    let max = if set { MAX_SET * 8 } else { max_count(message_type, max_data, cbm::SECTOR) as usize };
    if let Err(s) = commodore_range(&r, max as u32) {
        return (s, vec![]);
    }
    if test && params.is_none() {
        return (BAD_REQUEST, vec![]);
    }
    let Some(d) = d.drive(r.drive_number) else {
        return (OUT_OF_RANGE, vec![]);
    };
    if message_type == FORMAT_TRACK {
        if r.sector != 0 || r.track == 0 || r.track > d.last_track() || r.count != d.sectors_to_format(r.track) as u32 {
            return (BAD_REQUEST, vec![]);
        }
        if d.write_protected {
            return (WRITE_PROTECTED, vec![]);
        }
        return match d.format_track(r.track, [p[16], p[17]]) {
            Ok(()) => (OK, with_retries(0)),
            Err(None) => (TRACK_ERROR, failure([0; 3], 0, WRITE_RETRIES, "", start)),
            Err(Some(m)) => error(0, m),
        };
    }
    // The sectors the request is for, by their place in the range.
    let chosen: Vec<u32> = if set {
        let b = r.count.div_ceil(32) as usize * 4;
        let bits = &p[p.len().saturating_sub(b)..];
        let chosen: Vec<u32> = (0..r.count).filter(|&n| bits[n as usize / 8] & 1 << (n % 8) != 0).collect();
        let data = chosen.len() * cbm::SECTOR;
        if chosen.is_empty() || data > max_data || p.len() != 16 + b + if message_type == WRITE_SET { data } else { 0 } {
            return (BAD_REQUEST, vec![]);
        }
        chosen
    } else {
        (0..r.count).collect()
    };
    // Every sector has the same data.
    let want = params.map(|(seed, mask)| random_pattern(seed, mask, cbm::SECTOR));
    let (mut data, mut bad, mut differs) = (vec![0u8; chosen.len() * cbm::SECTOR], Vec::new(), Vec::new());
    let mut done_so_far = vec![false; chosen.len()];
    for n in rom_order(r.count) {
        let Some(i) = chosen.iter().position(|&c| c == n) else { continue };
        let sector = r.sector + n as u16;
        let done = match message_type {
            READ | READ_SET => if p[1] == ONE_TRY && !d.ignores_tries { d.read_once(r.track, sector) } else { d.read(r.track, sector) }.map(|s| {
                let at = i * cbm::SECTOR;
                data[at..at + cbm::SECTOR].copy_from_slice(&s);
            }),
            WRITE | WRITE_SET => {
                let at = 16 + i * cbm::SECTOR;
                d.write(r.track, sector, &p[at..at + cbm::SECTOR])
            }
            WRITE_TEST_PATTERN => d.write(r.track, sector, want.as_ref().unwrap()),
            _ => d.read(r.track, sector).map(|s| {
                if s[..] != want.as_ref().unwrap()[..] {
                    differs.push(n);
                }
            }),
        };
        match done {
            Ok(()) => done_so_far[i] = true,
            Err(_) if d.reports_changes && d.changed => return (MEDIA_CHANGED, vec![]),
            // A 1541 or 1571 compares a sector without its DOS, so any failure is the
            // sector's.
            Err(_) if message_type == VERIFY_TEST_PATTERN && matches!(d.model, cbm::D1541 | cbm::D1571) => bad.push(n),
            Err(m) if test && cbm::one_sector(&m) => bad.push(n),
            Err(m) => {
                let done = done_so_far.iter().take_while(|&&d| d).count() as u32;
                return error(if test { 0 } else { done }, m);
            }
        }
    }
    match message_type {
        READ | READ_SET => (OK, data),
        WRITE | WRITE_SET => (OK, vec![]),
        WRITE_TEST_PATTERN => (OK, [with_retries(0), bitmap(r.count, &bad)].concat()),
        _ => (OK, verify_response(r.count, 0, &bad, &differs)),
    }
}

/// The order the Disk Manager ROM does `count` sectors in, which isn't the
/// order of their numbers.
fn rom_order(count: u32) -> Vec<u32> {
    let mut order = Vec::new();
    let mut at = 0;
    while order.len() < count as usize {
        while order.contains(&at) {
            at = (at + 1) % count;
        }
        order.push(at);
        at = (at + 13) % count;
    }
    order
}

/// Checks the parts of a range the drive's DOS doesn't.
fn commodore_range(r: &Range, max: u32) -> Result<(), u8> {
    if r.size != cbm::SECTOR || r.count == 0 || r.count > max {
        return Err(BAD_REQUEST);
    }
    if r.side != 0 || r.drive_number > 1 || r.track > 255 || r.sector as u32 + r.count > 256 {
        return Err(OUT_OF_RANGE);
    }
    Ok(())
}

/// COPY_TRACK between Commodore drives, a sector at a time.
fn copy_sectors(drives: &mut [Option<Cbm>; 4], units: [usize; 2], p: &[u8]) -> (u8, Vec<u8>) {
    let start = Instant::now();
    let ranges = [range(p), range(&[&p[..8], &p[16..24]].concat())];
    for want in [BAD_REQUEST, OUT_OF_RANGE] {
        for (n, r) in ranges.iter().enumerate() {
            match commodore_range(r, MAX_COUNT) {
                Err(BAD_REQUEST) if want == BAD_REQUEST => return (BAD_REQUEST, vec![]),
                Err(s) if s == want => return (s, vec![n as u8, 0, 0, 0]),
                _ => {}
            }
        }
    }
    let failed = |message: String, n: u8| {
        let mut d = failure([0; 3], 0, 0, &message, start);
        d[3] = n;
        (DRIVE_ERROR, d)
    };
    let (mut unreadable, mut unwritten) = (Vec::new(), Vec::new());
    let count = ranges[0].count;
    for n in 0..count {
        let Some(from) = drives[units[0]].as_mut().expect("listed").drive(ranges[0].drive_number) else {
            return (OUT_OF_RANGE, vec![0; 4]);
        };
        let data = match from.read(ranges[0].track, ranges[0].sector + n as u16) {
            Ok(data) => data,
            Err(m) if cbm::one_sector(&m) => {
                unreadable.push(n);
                [0; cbm::SECTOR]
            }
            Err(m) => return failed(m, 0),
        };
        let Some(to) = drives[units[1]].as_mut().expect("listed").drive(ranges[1].drive_number) else {
            return (OUT_OF_RANGE, vec![1, 0, 0, 0]);
        };
        match to.write(ranges[1].track, ranges[1].sector + n as u16, &data) {
            Ok(()) => {}
            Err(m) if cbm::one_sector(&m) => unwritten.push(n),
            Err(m) => return failed(m, 1),
        }
    }
    (OK, [with_retries(0), bitmap(count, &unreadable), bitmap(count, &unwritten)].concat())
}

/// Sectors on a track of a floppy disk of `capacity` sectors: 22 for an HD disk
/// and 11 for a DD disk or none. Both have 80 cylinders and 2 heads.
fn sectors_per_track(capacity: u64) -> u32 {
    if capacity >= FLOPPY_TRACKS as u64 * 22 { 22 } else { FLOPPY_SPT }
}

/// The data of GENERATOR RANDOM: xorshift32 from `seed`, with `mask`
/// exclusive-ored into every long, big-endian.
pub fn random_pattern(seed: u32, mask: u32, len: usize) -> Vec<u8> {
    let mut x = seed;
    let mut data = Vec::with_capacity(len);
    while data.len() < len {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        data.extend_from_slice(&(x ^ mask).to_be_bytes());
    }
    data
}

/// A pseudo-terminal pair for a test: the simulator's end, then the client's
/// end with non-blocking writes, as the client opens a port.
#[cfg(test)]
pub fn pair() -> (serialport::TTYPort, serialport::TTYPort) {
    // ptsname isn't thread-safe on macOS.
    static PAIR: Mutex<()> = Mutex::new(());
    let (sim, pc) = {
        let _g = PAIR.lock().unwrap();
        serialport::TTYPort::pair().unwrap()
    };
    crate::pipe::set_nonblocking(std::os::fd::AsRawFd::as_raw_fd(&pc)).unwrap();
    (sim, pc)
}

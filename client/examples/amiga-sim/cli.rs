use std::fs::{File, OpenOptions};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Duration;

use clap::Parser;
use serialport::{SerialPort, TTYPort};

use crate::sim::apple;
use crate::sim::cbm::{self, Cbm, Place};
use crate::sim::{Action, Amiga, Config, Floppy};

#[derive(Parser)]
#[command(
    about = "Simulate an Amiga, or a C64 with Commodore drives, running the Disk Manager ROM.\n\
             Creates a serial port and displays the port's path for use with or-dm.\n\
             Use none in place of a file to leave a drive empty.\n\
             \n\
             Signals:\n  \
             SIGUSR1  Reset the machine\n  \
             SIGUSR2  Change DF0's or drive 8's disk to its next file",
    long_about = None
)]
struct Args {
    /// ADF files for DF0, in the order SIGUSR2 changes to them
    #[arg(long, value_name = "FILE", num_args = 1..)]
    df0: Vec<PathBuf>,

    /// ADF file for DF1
    #[arg(long, value_name = "FILE")]
    df1: Option<PathBuf>,

    /// ADF file for DF2
    #[arg(long, value_name = "FILE")]
    df2: Option<PathBuf>,

    /// ADF file for DF3
    #[arg(long, value_name = "FILE")]
    df3: Option<PathBuf>,

    /// D64, D67, D71, D80, D81, D82 or D90 files for drive 8, in the order SIGUSR2 changes to them. Simulates a C64
    #[arg(long, value_name = "FILE", num_args = 1.., conflicts_with_all = ["df0", "df1", "df2", "df3", "hd0", "hd1"])]
    drive8: Vec<PathBuf>,

    /// D64, D67, D71, D80, D81, D82 or D90 file for drive 9
    #[arg(long, value_name = "FILE", requires = "drive8")]
    drive9: Option<PathBuf>,

    /// D64, D67, D80 or D82 file for drive 8:1. Makes drive 8 a dual drive
    #[arg(long, value_name = "FILE", requires = "drive8", conflicts_with = "model")]
    drive8_1: Option<PathBuf>,

    /// D64, D67, D80 or D82 file for drive 9:1. Makes drive 9 a dual drive
    #[arg(long, value_name = "FILE", requires = "drive9")]
    drive9_1: Option<PathBuf>,

    /// DSK files for S6D1 and S6D2, in place of a C64 or an Amiga. Simulates an Apple IIe
    #[arg(long, value_name = "FILE", num_args = 1..=2, conflicts_with_all = ["df0", "df1", "df2", "df3", "hd0", "hd1", "drive8"])]
    s6: Vec<PathBuf>,

    /// Disk image file for S7D1, a drive a card controls
    #[arg(long, value_name = "FILE", requires = "s6")]
    s7: Option<PathBuf>,

    /// Stop answering after this many requests to S7D1
    #[arg(long, value_name = "N", requires = "s7")]
    s7_hang_after: Option<usize>,

    /// Make S6D1's disk unformatted
    #[arg(long, requires = "s6")]
    s6_blank: bool,

    /// Simulate a VIC-20 in place of a C64
    #[arg(long, requires = "drive8")]
    vic20: bool,

    /// Why drives 8 and 9 are slow, IDENTIFY's SLOW_REASON
    #[arg(long, value_name = "N", default_value_t = 0, requires = "drive8")]
    slow_reason: u8,

    /// Model of drive 8 [default: the one that formats its first file]
    #[arg(long, value_enum)]
    model: Option<Model>,

    /// Drive 8 sectors that fail to read, as TRACK:SECTOR, for example 17:5
    #[arg(long, value_name = "LIST", value_delimiter = ',', value_parser = place)]
    bad_sector: Vec<Place>,

    /// Drive 8 sectors that fail to write, as TRACK:SECTOR
    #[arg(long, value_name = "LIST", value_delimiter = ',', value_parser = place)]
    bad_sector_write: Vec<Place>,

    /// Cylinders of drive 8 accessed without its DOS, IDENTIFY's CYLINDERS
    #[arg(long, value_name = "N", default_value_t = 0)]
    cylinders: u16,

    /// Format drive 8's tracks without its DOS, with FORMAT_TRACK
    #[arg(long)]
    format_track: bool,

    /// Drive 8 tracks that fail to format, for example 17
    #[arg(long, value_name = "TRACKS", value_delimiter = ',')]
    bad_format: Vec<u8>,

    /// Take drive 8's disk out before the FORMAT_TRACK after this many
    #[arg(long, value_name = "N")]
    remove_after: Option<usize>,

    /// Hang drive 8 after this many requests to it
    #[arg(long, value_name = "N", requires = "drive8")]
    hang_after: Option<usize>,

    /// Milliseconds to wait for a drive that hangs
    #[arg(long, value_name = "MS", default_value_t = 30000, requires = "hang_after")]
    hang_ms: u64,

    /// Make drive 8's disk unformatted
    #[arg(long)]
    unformatted: bool,

    /// Write-protect DF0's or drive 8's disk
    #[arg(long)]
    protect: bool,

    /// DF0 sectors that fail to read, for example 135,136
    #[arg(long, value_name = "LBAS", value_delimiter = ',')]
    bad_read: Vec<u32>,

    /// DF0 tracks that fail to write, for example 12
    #[arg(long, value_name = "TRACKS", value_delimiter = ',')]
    bad_write: Vec<u32>,

    /// DF0 tracks that verify only after retries, as TRACK:RETRIES, for example 13:2
    #[arg(long, value_name = "LIST", value_delimiter = ',', value_parser = weak)]
    retry_read: Vec<(u32, u8)>,

    /// Disk image file for HD0, the IDE master
    #[arg(long, value_name = "FILE")]
    hd0: Option<PathBuf>,

    /// Disk image file for HD1, the IDE slave
    #[arg(long, value_name = "FILE")]
    hd1: Option<PathBuf>,

    /// Microseconds to send each byte. 80 is the A600's speed
    #[arg(long, value_name = "US", default_value_t = 0)]
    tx_us: u64,

    /// Microseconds to receive each byte
    #[arg(long, value_name = "US", default_value_t = 0)]
    rx_us: u64,

    /// Bytes lost, per million sent
    #[arg(long, value_name = "PPM", default_value_t = 0)]
    drop: u32,

    /// Bytes corrupted, per million sent
    #[arg(long, value_name = "PPM", default_value_t = 0)]
    corrupt: u32,

    /// One ROM log lines inserted, per million bytes sent
    #[arg(long, value_name = "PPM", default_value_t = 0)]
    log: u32,

    /// Reset the Amiga before request N, counting from 0
    #[arg(long, value_name = "N")]
    reset_at: Option<u64>,

    /// Most bytes of sectors in one READ or WRITE [default: 65024, or 256 for a C64]
    #[arg(long, value_name = "N", value_parser = clap::value_parser!(u32).range(256..=65516))]
    max_data: Option<u32>,

    /// Protocol version to report, as MAJOR.MINOR
    #[arg(long, default_value = "1.0", value_parser = version)]
    version: [u8; 2],

    /// Also make the serial port available at PATH
    #[arg(long, value_name = "PATH")]
    link: Option<PathBuf>,

    /// Display each request and fault
    #[arg(long, short)]
    verbose: bool,
}

#[derive(Clone, Copy, clap::ValueEnum)]
enum Model {
    #[value(name = "1541")]
    D1541,
    #[value(name = "1571")]
    D1571,
    #[value(name = "1581")]
    D1581,
    Sd2iec,
}

/// A drive's message after a reset, for a model or for the size of the image in
/// it.
fn message(model: Option<Model>, disk: Option<&File>) -> std::io::Result<&'static str> {
    Ok(match (model, disk.map(File::metadata).transpose()?.map(|m| m.len())) {
        (Some(Model::D1541), _) => cbm::D1541,
        (Some(Model::D1571), _) | (None, Some(cbm::D71)) => cbm::D1571,
        (Some(Model::D1581), _) | (None, Some(cbm::D81)) => cbm::D1581,
        (Some(Model::Sd2iec), _) => cbm::SD2IEC,
        (None, Some(cbm::D67)) => cbm::D2040,
        (None, Some(cbm::D80)) => cbm::D8050,
        (None, Some(cbm::D82)) => cbm::D8250,
        (None, Some(cbm::D90_SMALL)) => cbm::D9060,
        (None, Some(cbm::D90)) => cbm::D9090,
        (None, _) => cbm::D1541,
    })
}

fn version(s: &str) -> Result<[u8; 2], String> {
    let (a, b) = s.split_once('.').ok_or("expected MAJOR.MINOR")?;
    Ok([
        a.parse().map_err(|e| format!("{e}"))?,
        b.parse().map_err(|e| format!("{e}"))?,
    ])
}

fn place(s: &str) -> Result<Place, String> {
    let (track, sector) = s.split_once(':').ok_or("expected TRACK:SECTOR")?;
    Ok((
        track.parse().map_err(|e| format!("{e}"))?,
        sector.parse().map_err(|e| format!("{e}"))?,
    ))
}

fn weak(s: &str) -> Result<(u32, u8), String> {
    let (track, retries) = s.split_once(':').ok_or("expected TRACK:RETRIES")?;
    Ok((
        track.parse().map_err(|e| format!("{e}"))?,
        retries.parse().map_err(|e| format!("{e}"))?,
    ))
}

static SIGNALLED: AtomicBool = AtomicBool::new(false);
static CHANGE: AtomicBool = AtomicBool::new(false);

extern "C" fn on_usr1(_: libc::c_int) {
    SIGNALLED.store(true, Ordering::SeqCst);
}

extern "C" fn on_usr2(_: libc::c_int) {
    CHANGE.store(true, Ordering::SeqCst);
}

fn open(path: &Path) -> std::io::Result<File> {
    OpenOptions::new().read(true).write(true).open(path)
}

/// A disk image file, or None for `none`.
fn image(path: &Path) -> std::io::Result<Option<File>> {
    if path == Path::new("none") {
        return Ok(None);
    }
    open(path).map(Some).map_err(|e| std::io::Error::new(e.kind(), format!("{}: {e}", path.display())))
}

pub fn main() -> ExitCode {
    let args = Args::parse();
    let run = || -> std::io::Result<()> {
        let hd0 = args.hd0.as_deref().map(open).transpose()?;
        let hd1 = args.hd1.as_deref().map(open).transpose()?;
        let mut floppies: [Option<Floppy>; 4] = Default::default();
        if let Some(first) = args.df0.first() {
            floppies[0] = Some(Floppy {
                disk: image(first)?,
                write_protected: args.protect,
                bad_read: args.bad_read.iter().copied().collect(),
                bad_write: args.bad_write.iter().copied().collect(),
                weak: args.retry_read.iter().copied().collect(),
                ..Floppy::default()
            });
        }
        for (i, path) in [&args.df1, &args.df2, &args.df3].into_iter().enumerate() {
            if let Some(path) = path {
                floppies[i + 1] = Some(Floppy {
                    disk: image(path)?,
                    ..Floppy::default()
                });
            }
        }
        let floppies = Arc::new(std::sync::Mutex::new(floppies));
        let mut drives: [Option<Cbm>; 4] = Default::default();
        if let Some(first) = args.drive8.first() {
            let disk = image(first)?;
            drives[0] = Some(Cbm {
                model: message(args.model, disk.as_ref())?,
                disk,
                write_protected: args.protect,
                unformatted: args.unformatted,
                bad_read: args.bad_sector.iter().copied().collect(),
                bad_write: args.bad_sector_write.iter().copied().collect(),
                formats_tracks: args.format_track,
                cylinders: args.cylinders,
                bad_tracks: args.bad_format.iter().copied().collect(),
                remove_after: args.remove_after,
                hangs_after: args.hang_after,
                ..Cbm::default()
            });
        }
        if let Some(path) = &args.drive9 {
            let disk = image(path)?;
            drives[1] = Some(Cbm {
                model: message(None, disk.as_ref())?,
                disk,
                ..Cbm::default()
            });
        }
        for (d, path) in drives.iter_mut().zip([&args.drive8_1, &args.drive9_1]) {
            if let (Some(d), Some(path)) = (d, path) {
                if d.model == cbm::D1541 {
                    d.model = cbm::D4040;
                }
                d.second = Some(Box::new(Cbm { model: d.model, number: 1, disk: image(path)?, ..Cbm::default() }));
            }
        }
        let commodores = Arc::new(std::sync::Mutex::new(drives));
        let c64 = !args.drive8.is_empty();
        let apple = !args.s6.is_empty();
        let disk_iis: apple::DiskIIs = Arc::default();
        for (n, path) in args.s6.iter().enumerate() {
            let drive = apple::DiskII {
                disk: image(path)?,
                volume: 254,
                write_protected: n == 0 && args.protect,
                blank: if n == 0 && args.s6_blank { (0..40).collect() } else { Default::default() },
                ..Default::default()
            };
            disk_iis.lock().unwrap()[n] = Some(drive);
        }
        let block: apple::Blocks = Arc::default();
        if let Some(path) = &args.s7 {
            *block.lock().unwrap() = Some(apple::Block { disk: image(path)?, hangs_after: args.s7_hang_after, ..apple::Block::default() });
        }
        let disks: Vec<PathBuf> = if c64 { args.drive8.clone() } else { args.df0.clone() };
        let (pty, client_end) = TTYPort::pair()?;
        let path = client_end.name().unwrap_or_default();
        if let Some(link) = &args.link {
            let _ = std::fs::remove_file(link);
            std::os::unix::fs::symlink(&path, link)?;
        }
        println!("{path}");

        let reset = Arc::new(AtomicBool::new(false));
        unsafe { libc::signal(libc::SIGUSR1, on_usr1 as *const () as libc::sighandler_t) };
        unsafe { libc::signal(libc::SIGUSR2, on_usr2 as *const () as libc::sighandler_t) };
        let on_signal = reset.clone();
        let changer = floppies.clone();
        let cbm_changer = commodores.clone();
        thread::spawn(move || {
            let mut next = 1;
            loop {
                if SIGNALLED.swap(false, Ordering::SeqCst) {
                    on_signal.store(true, Ordering::SeqCst);
                }
                if CHANGE.swap(false, Ordering::SeqCst) && !disks.is_empty() {
                    let path = &disks[next % disks.len()];
                    next += 1;
                    match image(path) {
                        Ok(disk) if c64 => {
                            if let Some(d) = cbm_changer.lock().unwrap()[0].as_mut() {
                                d.insert(disk);
                                eprintln!("amiga-sim: 8: disk changed to {}", path.display());
                            }
                        }
                        Ok(disk) => {
                            if let Some(f) = changer.lock().unwrap()[0].as_mut() {
                                f.insert(disk);
                                eprintln!("amiga-sim: DF0: disk changed to {}", path.display());
                            }
                        }
                        Err(e) => eprintln!("amiga-sim: {e}"),
                    }
                }
                thread::sleep(Duration::from_millis(20));
            }
        });

        let reset_at = args.reset_at;
        let cfg = Config {
            drives: [hd0, hd1],
            floppies,
            commodores,
            disk_iis,
            block,
            version: args.version,
            machine: if apple { "Apple IIe" } else if args.vic20 { "VIC-20" } else if c64 { "C64" } else { "Amiga" },
            max_data: args.max_data.unwrap_or(if c64 { 256 } else if apple { 4096 } else { 65024 }) as usize,
            max_entries: 255,
            tx_byte: Duration::from_micros(args.tx_us),
            rx_byte: Duration::from_micros(args.rx_us),
            drop_ppm: args.drop,
            corrupt_ppm: args.corrupt,
            log_ppm: args.log,
            seed: std::process::id() as u64,
            script: Some(Box::new(move |r| {
                if Some(r.index) == reset_at {
                    vec![Action::Reset]
                } else {
                    vec![]
                }
            })),
            reset,
            verbose: args.verbose,
            t_session: crate::sim::T_SESSION,
            poll: crate::sim::POLL,
            wait_limit: Duration::from_millis(args.hang_ms),
            ide_type: crate::codes::ATA_DISK,
            ide_addressing: crate::codes::BY_LBA,
            slow_reason: args.slow_reason,
            restart: None,
        };
        // The client's end stays open here so the pseudo-terminal outlasts
        // each client that opens it.
        let _client_end = client_end;
        Amiga::new(pty, cfg).run()
    };
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("{e}");
            ExitCode::FAILURE
        }
    }
}

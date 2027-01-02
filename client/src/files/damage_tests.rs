//! Every command on image files that are cut short, random, or good ones with bytes changed.
//! None of them can end in a panic or run on without an end.
//!
//! An image is cut at the places that matter to its filesystem. With `ORDM_ROUNDS` in the
//! environment it is cut at every block, and has that many rounds of the others.

use std::collections::BTreeSet;
use std::io;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock, Mutex, mpsc};
use std::time::Duration;

use clap::Parser;

use super::*;
use crate::backend::{Backend, Ended, FileBackend};
use crate::disk::Disk;
use crate::fs::Device;
use crate::fs::ffs::tests::bytes;
use crate::layout::Layout;
use crate::layout::commodore::named;

#[derive(Parser)]
#[command(no_binary_name = true)]
struct Line {
    #[command(subcommand)]
    command: FileCommand,
}

/// The image file's disk in memory, so that a write doesn't reach the file.
struct InMemory {
    source: String,
    data: Vec<u8>,
    sector_size: usize,
    layout: Option<Layout>,
    ended: Arc<Ended>,
}

impl InMemory {
    /// Fails as `FileBackend::open` does.
    fn open(path: &Path) -> Result<Self, String> {
        let mut file = FileBackend::open(path)?;
        let (sector_size, sectors) = (file.sector_size(), file.sector_count());
        let mut data = vec![0; sectors as usize * sector_size];
        for (n, some) in data.chunks_mut(256 * sector_size).enumerate() {
            file.read(n as u64 * 256, some).map_err(|e| e.to_string())?;
        }
        Ok(Self { source: file.source(), data, sector_size, layout: file.layout(), ended: Arc::default() })
    }

    fn range(&self, lba: u64, len: usize) -> io::Result<std::ops::Range<usize>> {
        let at = (lba as usize).checked_mul(self.sector_size).filter(|at| at + len <= self.data.len());
        at.map(|at| at..at + len).ok_or_else(|| io::Error::from(io::ErrorKind::UnexpectedEof))
    }
}

impl Backend for InMemory {
    fn source(&self) -> String {
        self.source.clone()
    }

    fn sector_size(&self) -> usize {
        self.sector_size
    }

    fn sector_count(&self) -> u64 {
        (self.data.len() / self.sector_size) as u64
    }

    fn max_sectors(&self) -> u32 {
        2048
    }

    fn layout(&self) -> Option<Layout> {
        self.layout.clone()
    }

    fn read(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()> {
        let r = self.range(lba, buf.len())?;
        buf.copy_from_slice(&self.data[r]);
        Ok(())
    }

    fn write(&mut self, lba: u64, buf: &[u8]) -> io::Result<()> {
        let r = self.range(lba, buf.len())?;
        self.data[r].copy_from_slice(buf);
        Ok(())
    }

    fn ended(&self) -> Arc<Ended> {
        self.ended.clone()
    }
}

/// An image that `format` made, with files on it.
struct Base {
    name: String,
    extension: &'static str,
    data: Vec<u8>,
    /// The sizes that it is cut to without `ORDM_ROUNDS`.
    cuts: BTreeSet<usize>,
}

/// One set of images for all of the tests, and the directory with the files that are on them.
static BASES: LazyLock<(PathBuf, Vec<Base>)> = LazyLock::new(|| {
    let root = dir("bases");
    let bases = bases(&root);
    (root, bases)
});

/// The sizes to cut an image to: inside and at the end of the boot blocks, the map, the
/// directory and the first file. `blank` is the image as `format` made it, and `with_one` has
/// the first file too. `header` is the bytes before the disk's first block.
fn cuts(blank: &[u8], with_one: &[u8], header: usize) -> BTreeSet<usize> {
    // The boot blocks, which `format` can leave empty.
    let mut out = BTreeSet::from([0, 1, 255, 256, 257, 511, 512, 513, 1023, 1024, 1025, blank.len() - 1]);
    // The blocks with something in them, and those that the first file changes, in runs.
    let mut runs: Vec<(usize, usize)> = Vec::new();
    for (n, (before, after)) in blank[header..].chunks(256).zip(with_one[header..].chunks(256)).enumerate() {
        if before.iter().all(|&x| x == 0) && before == after {
            continue;
        }
        let at = header + n * 256;
        match runs.last_mut() {
            Some((_, end)) if *end == at => *end += 256,
            _ => runs.push((at, at + 256)),
        }
    }
    for (start, end) in runs {
        out.extend([start, start + 1, start + (end - start) / 2, end - 1, end, end + 1]);
    }
    out.retain(|&n| n < blank.len());
    out
}

pub(super) fn dir(name: &str) -> PathBuf {
    let d = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp/damage").join(name);
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

/// Runs one command in a session of its own, as `or-dm` does. Its words are separated by
/// tabs, as a file's name can have spaces.
pub(super) fn run(disk: &Arc<Disk>, line: &str) -> Result<(), String> {
    let command = Line::try_parse_from(line.split('\t')).expect("a command").command;
    let mut s = Session::open(disk.clone())?;
    s.answer_yes();
    s.run(&command)
}

/// The same for a command that can fail.
pub(super) fn command(disk: &Arc<Disk>, line: &str) {
    let _ = run(disk, line);
}

/// The files that are put on each image, and one to put on a damaged one.
fn pc_files(root: &Path) -> (PathBuf, PathBuf) {
    let tree = root.join("tree");
    std::fs::create_dir_all(tree.join("D/E")).unwrap();
    for (name, size) in [("A", 3000), ("B", 0), ("C", 30_000), ("D/F", 600), ("D/E/G", 100)] {
        std::fs::write(tree.join(name), bytes(size, size as u32)).unwrap();
    }
    let one = root.join("one");
    std::fs::write(&one, bytes(700, 7)).unwrap();
    (tree, one)
}

/// Each is made in a thread of its own, as most of the time is the file's writes reaching
/// the PC's disk.
fn bases(root: &Path) -> Vec<Base> {
    let (tree, _) = pc_files(root);
    let d90 = [named("D9060"), named("D9090")].map(|l| l.bytes());
    let all = [
        ("ffs", "adf", None, Some(901_120)),
        ("ofs", "adf", Some("ofs"), Some(901_120)),
        ("1541", "d64", None, None),
        ("2040", "d67", None, None),
        ("1571", "d71", None, None),
        ("8050", "d80", None, None),
        ("1581", "d81", None, None),
        ("8250", "d82", None, None),
        ("d9060", "d90", None, Some(d90[0])),
        ("dos33", "dsk", Some("dos33"), None),
        ("dsk-prodos", "dsk", Some("prodos"), None),
        ("do", "do", Some("dos33"), None),
        ("po", "po", Some("prodos"), None),
        ("d13", "d13", None, None),
        ("hdv", "hdv", Some("prodos"), Some(1 << 20)),
        ("2mg", "2mg", Some("prodos"), Some(1 << 20)),
        ("hdf", "hdf", Some("ffs-intl"), Some(2 << 20)),
    ];
    std::thread::scope(|scope| {
        let making = all.map(|(name, extension, fs, size)| {
            let tree = &tree;
            scope.spawn(move || base(root, tree, name, extension, fs, size))
        });
        making.into_iter().map(|b| b.join().expect("an image")).collect()
    })
}

fn base(root: &Path, tree: &Path, name: &str, extension: &'static str, fs: Option<&str>, size: Option<u64>) -> Base {
    let path = root.join(format!("{name}.{extension}"));
    if let Some(size) = size {
        std::fs::File::create(&path).unwrap().set_len(size).unwrap();
    }
    let image = path.to_str().unwrap();
    let mut words = vec!["or-dm", "format", "--yes", "--image", image];
    if let Some(fs) = fs {
        words.extend(["--fs", fs]);
    }
    crate::tests::run_format(&words).unwrap_or_else(|e| panic!("{name}: {e}"));
    let blank = std::fs::read(&path).unwrap();
    let disk = Arc::new(Disk::new(Box::new(FileBackend::open(&path).unwrap())));
    let volume = volume_of(&disk).unwrap_or_else(|| panic!("{name}: no volume"));
    let mut with_one = Vec::new();
    for entry in ["A", "B", "C", "D"] {
        command(&disk, &format!("put\t-r\t{}\t{volume}", tree.join(entry).display()));
        if entry == "A" {
            with_one = std::fs::read(&path).unwrap();
        }
    }
    // What only some disks have: GEOS and REL files, subdirectories and links.
    let data = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/fs/cbm/testdata");
    for cvt in ["records.cvt", "single.cvt"] {
        command(&disk, &format!("put\t{}\t{volume}", data.join(cvt).display()));
    }
    command(&disk, &format!("mkdir\t--blocks\t120\t{volume}S"));
    command(&disk, &format!("put\t{}\t{volume}S/T", tree.join("A").display()));
    drop(disk);
    if fs.is_some_and(|f| f.starts_with("ffs") || f == "ofs") || extension == "adf" {
        add_links(&path);
    }
    let data = std::fs::read(&path).unwrap();
    let cuts = cuts(&blank, &with_one, if extension == "2mg" { 64 } else { 0 });
    Base { name: name.to_string(), extension, data, cuts }
}

/// A hard link and a soft link to A in the root.
fn add_links(path: &Path) {
    let disk = Arc::new(Disk::new(Box::new(FileBackend::open(path).unwrap())));
    let dev = match crate::fs::ffs::rdb::Rdb::read(&disk).unwrap() {
        Some(rdb) => {
            let p = &rdb.partitions[0];
            Device::new(disk.clone(), p.first_byte(), p.bytes(), p.block_size() as usize, p.reserved)
        }
        None => Device::new(disk.clone(), 0, disk.size(), 512, 2),
    };
    let mut fs = crate::fs::ffs::Ffs::open(dev).unwrap();
    crate::fs::ffs::tests::link(&mut fs, "H", crate::fs::ffs::ST_LINKFILE, "A");
    crate::fs::ffs::tests::link(&mut fs, "S", crate::fs::ffs::ST_SOFTLINK, "D/F");
}

/// The name a path on the disk starts with, for example `8:`.
pub(super) fn volume_of(disk: &Arc<Disk>) -> Option<String> {
    let s = Session::open(disk.clone()).ok()?;
    s.parts.first().map(|p| format!("{}:", p.name))
}

/// Opens `path` and runs the commands on it. `Err` has the panic's message.
fn try_image(path: &Path, work: &Path) -> Result<(), String> {
    let (path, work) = (path.to_path_buf(), work.to_path_buf());
    let (send, done) = mpsc::channel();
    let case = std::thread::spawn(move || {
        let r = catch_unwind(AssertUnwindSafe(|| commands(&path, &work)));
        let _ = send.send(r.map_err(|p| {
            let text = p.downcast_ref::<String>().cloned();
            text.or_else(|| p.downcast_ref::<&str>().map(|s| s.to_string())).unwrap_or_default()
        }));
    });
    let r = done.recv_timeout(Duration::from_secs(60)).unwrap_or_else(|_| Err("no end".to_string()));
    if r != Err("no end".to_string()) {
        case.join().unwrap();
    }
    r
}

fn commands(path: &Path, work: &Path) {
    let Ok(memory) = InMemory::open(path) else { return };
    let disk = Arc::new(Disk::new(Box::new(memory)));
    // The shell starts on a disk without a volume.
    let _ = Session::open_shell(disk.clone());
    let Some(v) = volume_of(&disk) else { return };
    let got = work.join("got/a/b/c");
    let _ = std::fs::remove_dir_all(work.join("got"));
    std::fs::create_dir_all(&got).unwrap();
    let one = work.join("one");
    let tree = work.join("tree");
    let (got, one, tree) = (got.display(), one.display(), tree.join("D"));
    for line in [
        "info\t--free".to_string(),
        format!("ls\t{v}"),
        format!("ls\t{v}D"),
        format!("ls\t{v}D/E"),
        format!("type\t{v}A"),
        format!("get\t-r\t--yes\t{v}\t{got}"),
        "validate".to_string(),
        format!("put\t--yes\t{one}\t{v}NEW"),
        format!("cp\t-r\t--yes\t{v}D\t{v}Z"),
        format!("mkdir\t{v}M"),
        format!("mv\t--yes\t{v}A\t{v}M"),
        format!("mv\t--yes\t{v}C\t{v}C2"),
        format!("rm\t--yes\t--force\t{v}B"),
        format!("put\t-r\t--yes\t--force\t{}\t{v}", tree.display()),
        format!("rm\t--yes\t--force\t{v}D/F"),
        format!("rm\t--yes\t--force\t{v}D/E"),
        format!("rm\t--yes\t--force\t{v}D"),
        format!("ls\t{v}"),
        format!("get\t--yes\t{v}H\t{got}"),
        format!("rm\t--yes\t--force\t{v}H"),
        format!("ls\t{v}S"),
        format!("get\t-r\t--yes\t{v}S\t{got}"),
        format!("get\t--yes\t{v}Records Test\t{got}"),
        format!("cp\t--yes\t{v}single\t{v}single2"),
        format!("rm\t--yes\t--force\t{v}Records Test"),
        format!("rm\t--yes\t--force\t{v}S"),
        "info\t--free".to_string(),
    ] {
        command(&disk, &line);
    }
}

/// Runs `cases` of each base on the images that `image` makes of them, shared between threads.
/// Panics with one case for each different way that they fail.
fn try_images<C: Sync>(name: &str, cases: impl Fn(&Base) -> Vec<C>, image: impl Fn(&Base, &C) -> (String, Vec<u8>) + Sync) {
    let root = dir(name);
    let bases = &BASES.1;
    let cases: Vec<(&Base, C)> = bases.iter().flat_map(|b| cases(b).into_iter().map(move |c| (b, c))).collect();
    let (next, failed) = (AtomicUsize::new(0), Mutex::new(Vec::new()));
    let threads = std::thread::available_parallelism().map_or(1, |n| n.get().min(4));
    std::thread::scope(|scope| {
        for thread in 0..threads {
            let work = root.join(thread.to_string());
            std::fs::create_dir_all(&work).unwrap();
            pc_files(&work);
            let (cases, next, failed, image) = (&cases, &next, &failed, &image);
            scope.spawn(move || {
                loop {
                    let n = next.fetch_add(1, Ordering::Relaxed);
                    let Some((base, case)) = cases.get(n) else { break };
                    let (what, data) = image(base, case);
                    let path = work.join(format!("image.{}", base.extension));
                    std::fs::write(&path, data).unwrap();
                    if let Err(why) = try_image(&path, &work) {
                        failed.lock().unwrap().push((n, why, format!("{} {what}", base.name)));
                    }
                }
            });
        }
    });
    let mut failed = failed.into_inner().unwrap();
    failed.sort();
    let mut seen = BTreeSet::new();
    let shown: Vec<String> = failed.into_iter().filter(|(_, why, _)| seen.insert(why.clone())).map(|(_, why, case)| format!("{case}: {why}")).collect();
    assert!(shown.is_empty(), "{}", shown.join("\n"));
}

/// A xorshift generator, so that each case is the same in every run.
struct Random(u64);

impl Random {
    /// The generator of one case.
    fn new(seed: u64, base: &Base, round: usize) -> Self {
        let mut random = Random(base.name.bytes().fold(seed, |n, b| n.rotate_left(8) ^ b as u64) ^ (round as u64) << 40 | 1);
        (0..8).for_each(|_| _ = random.below(1));
        random
    }

    fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % n as u64) as usize
    }
}

/// A directory that is inside itself ends a copy of the tree it is in.
#[test]
fn a_directory_inside_itself_ends_in_an_error() {
    let root = dir("loop");
    let base = |name: &str| BASES.1.iter().find(|b| b.name == name).expect("a base");
    // Where `bytes` is first in an image.
    let at = |data: &[u8], bytes: &[u8]| data.windows(bytes.len()).position(|w| w == bytes).expect("an entry");
    for name in ["hdv", "ffs", "1581"] {
        let base = base(name);
        let path = root.join(format!("loop.{}", base.extension));
        std::fs::write(&path, &base.data).unwrap();
        let disk = Arc::new(Disk::new(Box::new(InMemory::open(&path).unwrap())));
        let v = volume_of(&disk).unwrap();
        // The directory `D/E`, or `S/T`, is made to be the directory it is in.
        let (top, inner) = match name {
            "hdv" => {
                run(&disk, &format!("mkdir\t{v}L")).unwrap();
                run(&disk, &format!("mkdir\t{v}L/M")).unwrap();
                ("L", "M")
            }
            "ffs" => {
                run(&disk, &format!("mkdir\t{v}L")).unwrap();
                run(&disk, &format!("mkdir\t{v}L/M")).unwrap();
                ("L", "M")
            }
            _ => {
                run(&disk, &format!("mkdir\t--blocks\t400\t{v}L")).unwrap();
                run(&disk, &format!("mkdir\t--blocks\t120\t{v}L/M")).unwrap();
                ("L", "M")
            }
        };
        let mut data = vec![0; disk.size() as usize];
        for (n, sector) in data.chunks_mut(disk.sector_size()).enumerate() {
            sector.copy_from_slice(&disk.read(n as u64 * sector.len() as u64, sector.len()).unwrap());
        }
        match name {
            // A subdirectory's entry has its first block at 0x11.
            "hdv" => {
                let (l, m) = (at(&data, &[0xD1, b'L']), at(&data, &[0xD1, b'M']));
                disk.write((m + 0x11) as u64, &data[l + 0x11..l + 0x13]).unwrap();
            }
            // A partition's entry has its type, its place, its name and, at the end, its size.
            "1581" => {
                let named = |name: u8| at(&data, &[name, 0xA0, 0xA0, 0xA0, 0xA0, 0xA0, 0xA0, 0xA0, 0xA0, 0xA0, 0xA0, 0xA0, 0xA0, 0xA0, 0xA0, 0xA0]) - 5;
                let (l, m) = (named(b'L'), named(b'M'));
                disk.write((m + 3) as u64, &data[l + 3..l + 5]).unwrap();
                disk.write((m + 30) as u64, &data[l + 30..l + 32]).unwrap();
            }
            _ => {
                let device = Device::new(disk.clone(), 0, disk.size(), 512, 2);
                let mut fs = crate::fs::ffs::Ffs::open(device).unwrap();
                crate::fs::ffs::tests::contain(&mut fs, &["L", "M"]);
            }
        }
        let got = root.join(format!("got-{name}"));
        for line in [format!("get\t-r\t{v}{top}\t{}", got.display()), format!("cp\t-r\t{v}{top}\t{v}COPY")] {
            let error = run(&disk, &line).unwrap_err();
            assert!(error.starts_with(&format!("{v}{top}/{inner}")) && error.contains("the directory is damaged"), "{name}: {error}");
        }
    }
}

/// A ProDOS subdirectory's entry can have no first block.
#[test]
fn a_subdirectory_without_a_block_ends_in_an_error() {
    let root = dir("empty-key");
    let base = BASES.1.iter().find(|b| b.name == "hdv").expect("a base");
    let path = root.join("empty-key.hdv");
    std::fs::write(&path, &base.data).unwrap();
    let disk = Arc::new(Disk::new(Box::new(InMemory::open(&path).unwrap())));
    let v = volume_of(&disk).unwrap();
    run(&disk, &format!("mkdir\t{v}L")).unwrap();
    // A subdirectory's entry has its first block at 0x11. The volume directory starts at block 2.
    let directory = disk.read(1024, 2048).unwrap();
    let entry = directory.windows(2).position(|w| w == [0xD1, b'L']).expect("an entry");
    disk.write((1024 + entry + 0x11) as u64, &[0, 0]).unwrap();
    let error = run(&disk, &format!("ls\t{v}L")).unwrap_err();
    assert!(error.contains("the directory is damaged"), "{error}");
}

#[test]
fn images_cut_short() {
    try_images(
        "short",
        |base| match rounds() {
            None => base.cuts.iter().copied().collect(),
            Some(_) => {
                // Each block, and a size that isn't a whole number of them.
                let step = if base.data.len() <= 1 << 20 { 256 } else { 512 };
                (0..base.data.len()).filter(|&n| n % step == 0 || n % step == 1).collect()
            }
        },
        |base, &size| (format!("cut to {size} bytes"), base.data[..size].to_vec()),
    );
}

#[test]
fn images_of_random_bytes() {
    try_images(
        "random",
        |_| (0..rounds().unwrap_or(ROUNDS)).collect(),
        |base, &round| {
            let mut random = Random::new(0x9E37_79B9_7F4A_7C15, base, round);
            // The size of a good one, then of any number of blocks up to it.
            let len = if round % 2 == 0 { base.data.len() } else { 512 * (1 + random.below(base.data.len() / 512)) };
            // Any byte, mostly small ones, which are tracks, sectors and block numbers.
            let most = [256, 40, 2][round % 3];
            let mut data: Vec<u8> = (0..len).map(|_| random.below(most) as u8).collect();
            if base.extension == "2mg" && len >= 64 {
                data[..64].copy_from_slice(&base.data[..64]);
            }
            (format!("random, round {round}"), data)
        },
    );
}

#[test]
fn images_with_bytes_changed() {
    try_images(
        "changed",
        |_| (0..4 * rounds().unwrap_or(ROUNDS)).collect(),
        |base, &round| {
            let mut random = Random::new(0x2545_F491_4F6C_DD1D, base, round);
            // The directories and maps: blocks with something in them and many zeros, unlike
            // the files' random bytes.
            let used: Vec<usize> = base.data.chunks(256).enumerate().filter(|(_, b)| b.iter().any(|&x| x != 0) && b.iter().filter(|&&x| x == 0).count() > 12).map(|(n, _)| n * 256).collect();
            let mut data = base.data.clone();
            for _ in 0..1 + random.below(12) {
                let at = used[random.below(used.len())] + random.below(256);
                let n = [1, 1, 2, 4][random.below(4)].min(data.len() - at);
                let value = match random.below(6) {
                    0 => 0,
                    1 => 0xFF,
                    2 => random.below(8) as u8,
                    3 => random.below(40) as u8,
                    4 => data[at].wrapping_add(1),
                    _ => random.below(256) as u8,
                };
                data[at..at + n].fill(value);
            }
            (format!("changed, round {round}"), data)
        },
    );
}

/// Rounds of random and changed images without `ORDM_ROUNDS`.
const ROUNDS: usize = 4;

fn rounds() -> Option<usize> {
    std::env::var("ORDM_ROUNDS").ok().map(|n| n.parse().unwrap())
}

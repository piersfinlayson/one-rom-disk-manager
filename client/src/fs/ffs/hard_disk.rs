//! The format command: an RDB with one bootable FFS partition, written to the
//! backend directly.

use std::io;
use std::sync::Arc;

use super::amiga_name;
use super::empty::{DOS3, Empty};
use super::rdb::{self, Geometry, PART_BLOCK, Partition, RDSK_BLOCK};
use crate::backend::Backend;
use crate::disk::Disk;
use crate::files;
use crate::fs::DateStamp;
use crate::layout::amiga::SECTOR_SIZE;

/// Blocks in the first 4 GiB of the drive, the most the A600's scsi.device
/// can reach.
const FOUR_GIB_BLOCKS: u64 = (1 << 32) / SECTOR_SIZE as u64;

/// Lays out a drive of `sectors`. Without `entire_disk` the partition ends
/// within the first 4 GiB.
pub fn plan(sectors: u64, entire_disk: bool) -> Option<(Geometry, Partition)> {
    let geo = Geometry::for_sectors(sectors)?;
    let mut cylinders = geo.cylinders;
    if !entire_disk {
        cylinders = cylinders.min((FOUR_GIB_BLOCKS / geo.cylinder_blocks() as u64) as u32);
    }
    let part = Partition {
        name: "DH0",
        low_cylinder: geo.rdb_cylinders,
        high_cylinder: cylinders - 1,
        dos_type: DOS3,
        bootable: true,
    };
    Some((geo, part))
}

/// Writes the RDB and an empty volume called `name`. The RDB is written last.
/// `progress` is called with the blocks written so far and the total.
pub fn write(
    backend: &mut dyn Backend,
    geo: &Geometry,
    part: &Partition,
    name: &[u8],
    time: DateStamp,
    progress: &mut dyn FnMut(u32, u32),
) -> io::Result<()> {
    let ffs = Empty::new(part.blocks(geo));
    let base = part.first_block(geo) as u64;
    let bitmap = ffs.bitmap_blocks();
    let total = bitmap.len() as u32 + 5;
    let chunk = backend.max_sectors().max(1);
    let mut n = bitmap.start;
    while n < bitmap.end {
        crate::stop::check()?;
        let k = chunk.min(bitmap.end - n);
        let buf: Vec<u8> = (n..n + k).flat_map(|b| ffs.bitmap_block(b)).collect();
        backend.write(base + n as u64, &buf)?;
        n += k;
        progress(n - bitmap.start, total);
    }
    let blocks: [(u64, &[u8]); 4] = [
        (base + ffs.root() as u64, &ffs.root_block(name, time)),
        (base, &ffs.boot_block(part.dos_type)),
        (PART_BLOCK as u64, &rdb::part(geo, part)),
        (RDSK_BLOCK as u64, &rdb::rdsk(geo)),
    ];
    let mut done = bitmap.len() as u32;
    for (lba, data) in blocks {
        crate::stop::check()?;
        for (i, s) in data.chunks(SECTOR_SIZE).enumerate() {
            backend.write(lba + i as u64, s)?;
        }
        done += (data.len() / SECTOR_SIZE) as u32;
        progress(done, total);
    }
    Ok(())
}

/// The longest volume name.
const MAX_LABEL: usize = 30;

/// Checks `--name` and converts it to the Amiga's Latin-1.
pub fn volume_label(name: &str) -> Result<Vec<u8>, String> {
    if name.contains(':') || name.contains('/') {
        return Err("--name: can't contain : or /".into());
    }
    if name.chars().count() > MAX_LABEL {
        return Err(format!("--name: too long, maximum {MAX_LABEL} characters"));
    }
    amiga_name(name, MAX_LABEL).map_err(|e| format!("--name: {e}"))
}

fn size(blocks: u64) -> String {
    let bytes = blocks * SECTOR_SIZE as u64;
    if bytes >= 1 << 30 {
        format!("{:.2} GiB", bytes as f64 / (1u64 << 30) as f64)
    } else {
        format!("{:.1} MiB", bytes as f64 / (1u64 << 20) as f64)
    }
}

/// Displays what will be written, prompts for confirmation on the terminal
/// unless `yes` is set, then writes it. Returns false if the user declined.
pub fn run(disk: &Arc<Disk>, name: &str, entire_disk: bool, yes: bool) -> Result<bool, String> {
    let label = volume_label(name)?;
    let source = disk.source();
    let (geo, part) = plan(disk.size() / SECTOR_SIZE as u64, entire_disk)
        .ok_or_else(|| format!("{source}: too small to partition"))?;
    let existing = match files::volume_names(disk).as_slice() {
        [] => String::new(),
        [one] => format!(" (existing volume: {one})"),
        many => format!(" (existing volumes: {})", many.join(", ")),
    };
    println!("Format {source}{existing}");
    println!("  Partition: {}, {}, bootable", part.name, size(part.blocks(&geo) as u64));
    println!("  Volume: {name}");
    println!("  Filesystem: FFS international (DOS\\3)");
    let unused = (geo.cylinders - 1 - part.high_cylinder) as u64 * geo.cylinder_blocks() as u64;
    if unused > 0 {
        println!(
            "The last {} of the disk won't be partitioned because it is past 4 GiB. Use \
             --entire-disk to include it.",
            size(unused)
        );
    }
    if !yes && !files::confirm()? {
        println!("Cancelled.");
        return Ok(false);
    }
    let mut status = crate::floppy::Status::new();
    let mut progress = |done: u32, total: u32| {
        status.show(format!("Writing: {}%", done as u64 * 100 / total as u64));
    };
    let r = disk.raw(|b| write(b, &geo, &part, &label, DateStamp::now(), &mut progress));
    status.end();
    r.map_err(|e| match e.kind() {
        io::ErrorKind::Interrupted => format!("Format aborted. {source} partially erased."),
        _ => format!("{}\nFormat failed. {source} may be partially erased.", crate::text::os(&e)),
    })?;
    println!("Formatted {source}");
    println!("  Partition: {}", part.name);
    println!("  Volume: {name}");
    Ok(true)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::backend::FileBackend;
    use crate::longs::get;
    use std::collections::HashSet;
    use std::fs::File;
    use std::os::unix::fs::FileExt;
    use std::path::PathBuf;

    #[test]
    fn volume_label_errors_name_the_option() {
        assert_eq!(volume_label("a:b").unwrap_err(), "--name: can't contain : or /");
        assert_eq!(volume_label("a/b").unwrap_err(), "--name: can't contain : or /");
        assert_eq!(volume_label(&"x".repeat(31)).unwrap_err(), "--name: too long, maximum 30 characters");
        assert!(volume_label("\u{4e2d}").unwrap_err().starts_with("--name: "));
        assert_eq!(volume_label("Work").unwrap(), b"Work");
    }

    const TIME: DateStamp = DateStamp {
        days: 17_500,
        minutes: 600,
        ticks: 1234,
    };

    fn image(name: &str, bytes: u64) -> PathBuf {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("build/test-tmp");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(name);
        let f = File::create(&path).unwrap();
        f.set_len(bytes).unwrap();
        path
    }

    struct Image(File);

    impl Image {
        fn block(&self, n: u64) -> Vec<u8> {
            let mut b = vec![0u8; SECTOR_SIZE];
            self.0.read_exact_at(&mut b, n * SECTOR_SIZE as u64).unwrap();
            b
        }
    }

    fn sums_to_zero(b: &[u8], longs: usize) -> bool {
        (0..longs).fold(0u32, |s, i| s.wrapping_add(get(b, i))) == 0
    }

    struct Checked {
        low_cyl: u64,
        high_cyl: u64,
        cyl_blocks: u64,
    }

    /// Formats an image of `bytes` and checks every block written, decoding
    /// them independently of the writer.
    fn format_and_check(file: &str, bytes: u64, entire_disk: bool) -> Checked {
        let path = image(file, bytes);
        let mut backend = FileBackend::open(&path).unwrap();
        let (geo, part) = plan(backend.sector_count(), entire_disk).unwrap();
        let mut last = (0, 0);
        write(&mut backend, &geo, &part, b"Work", TIME, &mut |d, t| last = (d, t)).unwrap();
        assert_eq!(last.0, last.1);
        let img = Image(File::open(&path).unwrap());
        let sectors = bytes / SECTOR_SIZE as u64;

        let rdsk = img.block(0);
        assert_eq!(&rdsk[0..4], b"RDSK");
        assert_eq!(get(&rdsk, 1), 64);
        assert!(sums_to_zero(&rdsk, 64));
        assert_eq!(get(&rdsk, 4), 512);
        assert_eq!(get(&rdsk, 7), 1);
        let (cyls, secs, heads) = (get(&rdsk, 16) as u64, get(&rdsk, 17) as u64, get(&rdsk, 18) as u64);
        let cyl_blocks = get(&rdsk, 36) as u64;
        assert_eq!(cyl_blocks, secs * heads);
        assert!(cyls <= 65535);
        assert!(cyls * cyl_blocks <= sectors && (cyls + 1) * cyl_blocks > sectors);
        assert_eq!(get(&rdsk, 35) as u64, cyls - 1);
        assert_eq!(get(&rdsk, 33) as u64 + 1, get(&rdsk, 34) as u64 * cyl_blocks);

        let part = img.block(1);
        assert_eq!(&part[0..4], b"PART");
        assert!(sums_to_zero(&part, 64));
        assert_eq!(get(&part, 4), 0xFFFF_FFFF);
        assert_eq!(get(&part, 5), 1);
        assert_eq!(&part[36..40], b"\x03DH0");
        assert_eq!(get(&part, 33), 128);
        assert_eq!(get(&part, 35) as u64, heads);
        assert_eq!(get(&part, 37) as u64, secs);
        assert_eq!(get(&part, 38), 2);
        assert_eq!(get(&part, 48), 0x444F_5303);
        let (low_cyl, high_cyl) = (get(&part, 41) as u64, get(&part, 42) as u64);
        assert_eq!(low_cyl, get(&rdsk, 34) as u64);
        let first = low_cyl * cyl_blocks;
        let blocks = (high_cyl - low_cyl + 1) * cyl_blocks;

        let boot = img.block(first);
        assert_eq!(&boot[0..4], b"DOS\x03");

        let root_n = (2 + blocks - 1) / 2;
        let root = img.block(first + root_n);
        assert_eq!(get(&root, 0), 2);
        assert_eq!(get(&root, 3), 72);
        assert!(sums_to_zero(&root, 128));
        assert!((6..78).all(|i| get(&root, i) == 0));
        assert_eq!(get(&root, 78), 0xFFFF_FFFF);
        assert_eq!(&root[432..437], b"\x04Work");
        assert_eq!(get(&root, 127), 1);
        for at in [105, 118, 121] {
            assert_eq!(
                (get(&root, at), get(&root, at + 1), get(&root, at + 2)),
                (17_500, 600, 1234)
            );
        }

        // Follow the bitmap pointers from the root through the extension
        // blocks.
        let mut bitmaps: Vec<u64> = (79..104)
            .map(|i| get(&root, i) as u64)
            .take_while(|&b| b != 0)
            .collect();
        let mut meta = vec![root_n];
        let mut ext = get(&root, 104) as u64;
        while ext != 0 {
            meta.push(ext);
            let e = img.block(first + ext);
            bitmaps.extend((0..127).map(|i| get(&e, i) as u64).take_while(|&b| b != 0));
            ext = get(&e, 127) as u64;
        }
        meta.extend(&bitmaps);
        let meta: HashSet<u64> = meta.into_iter().collect();
        assert_eq!(bitmaps.len() as u64, (blocks - 2).div_ceil(127 * 32));
        assert_eq!(meta.len() - 1 - bitmaps.len(), bitmaps.len().saturating_sub(25).div_ceil(127));

        let mut free = 0u64;
        for (k, &bm) in bitmaps.iter().enumerate() {
            let b = img.block(first + bm);
            assert!(sums_to_zero(&b, 128));
            for l in 1..128 {
                let v = get(&b, l);
                for bit in 0..32 {
                    let n = 2 + (k as u64 * 127 + l as u64 - 1) * 32 + bit;
                    let is_free = v & (1 << bit) != 0;
                    let expect = n < blocks && !meta.contains(&n);
                    assert_eq!(is_free, expect, "bitmap bit for block {n}");
                    free += is_free as u64;
                }
            }
        }
        assert_eq!(free, blocks - 2 - meta.len() as u64);
        Checked {
            low_cyl,
            high_cyl,
            cyl_blocks,
        }
    }

    #[test]
    fn formats_small_drive_without_extension_blocks() {
        let c = format_and_check("fmt-small.hdf", 32 << 20, false);
        assert!((c.high_cyl - c.low_cyl + 1) * c.cyl_blocks < 25 * 4064);
    }

    #[test]
    fn formats_card_sized_drive() {
        let c = format_and_check("fmt-card.hdf", 7_744_512 * 512, false);
        assert_eq!((c.low_cyl, c.high_cyl, c.cyl_blocks), (8, 60503, 128));
    }

    #[test]
    fn stops_partition_at_4_gib() {
        let c = format_and_check("fmt-6g.hdf", 6 << 30, false);
        assert_eq!((c.high_cyl + 1) * c.cyl_blocks * 512, 1 << 32);
    }

    #[test]
    fn entire_disk_goes_past_4_gib() {
        let bytes = (6u64 << 30) + 3 * 512;
        let c = format_and_check("fmt-6g-entire.hdf", bytes, true);
        let end = (c.high_cyl + 1) * c.cyl_blocks * 512;
        assert!(end > 1 << 32 && end <= bytes && end + c.cyl_blocks * 512 > bytes);
    }

    #[test]
    fn rejects_tiny_drive() {
        assert!(plan(32, false).is_none());
    }
}

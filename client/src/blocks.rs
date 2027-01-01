//! Copies of a disk of 512-byte blocks in an Apple II's drive that a card controls: a 3.5
//! inch disk or a hard disk. Its image has every block in order.

use std::io::{self, Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::Arc;

use crate::backend::Fault;
use crate::disk::Disk;
use crate::files::{self, Progress, floppy_name};
use crate::floppy::{Status, check_writable, describe, fail, with_state};
use crate::image::{self, TwoMg};
use crate::layout::HARD_DISK_SECTOR;
use crate::stop;

/// Whether the drive is one of these.
pub fn is_blocks(disk: &Disk) -> bool {
    disk.drive().is_some_and(|d| d.is_block())
}

/// Reads or writes in requests as large as the drive allows, and one block at a time after
/// a request that fails. `at` does it for a run of blocks, from its first and its bytes.
/// Returns the blocks that failed.
fn each(
    disk: &Disk,
    blocks: u64,
    mut at: impl FnMut(u64, std::ops::Range<usize>) -> io::Result<()>,
    mut done: impl FnMut(u64, u64) -> io::Result<()>,
) -> io::Result<Vec<u64>> {
    let most = disk.raw(|b| Ok(b.max_sectors()))? as u64;
    let bytes = |first: u64, n: u64| first as usize * HARD_DISK_SECTOR..(first + n) as usize * HARD_DISK_SECTOR;
    let mut bad = Vec::new();
    let mut first = 0;
    while first < blocks {
        stop::check()?;
        let n = most.min(blocks - first);
        if let Err(e) = at(first, bytes(first, n)) {
            if !matches!(Fault::of(&e), Some(Fault::Drive { .. })) {
                return Err(e);
            }
            for one in first..first + n {
                stop::check()?;
                match at(one, bytes(one, 1)) {
                    Err(e) if matches!(Fault::of(&e), Some(Fault::Drive { .. })) => bad.push(one),
                    r => r?,
                }
            }
        }
        done(first, n)?;
        first += n;
    }
    Ok(bad)
}

fn list(blocks: &[u64]) -> String {
    blocks.iter().map(u64::to_string).collect::<Vec<_>>().join(", ")
}

/// Fails for a file whose extension isn't for a disk of blocks.
fn check_extension(disk: &Disk, file: &Path) -> Result<(), String> {
    match image::has_blocks(file) {
        true => Ok(()),
        false => Err(format!("{}: {} required for {}", file.display(), image::blocks_required(), floppy_name(disk))),
    }
}

/// Reads the disk to an image file. Returns false if any block couldn't be read, which is
/// zeros in the file.
pub fn read_disk(disk: &Arc<Disk>, file: &Path, yes: bool) -> Result<bool, String> {
    check_extension(disk, file)?;
    if disk.size() == 0 {
        return Err(format!("{}: no disk", floppy_name(disk)));
    }
    if file.exists() && !yes && !files::ask(&format!("Replace {}?", file.display()))? {
        println!("Skipped {}", file.display());
        return Ok(true);
    }
    let name = file.file_name().map_or_else(|| file.display().to_string(), |n| n.to_string_lossy().into_owned());
    let mut out = std::fs::File::create(file).map_err(|e| format!("{}: {}", file.display(), crate::text::os(&e)))?;
    let start = if image::is_two_mg(file) { TwoMg::HEADER as u64 } else { 0 };
    let blocks = disk.size() / HARD_DISK_SECTOR as u64;
    let mut progress = Progress::new(&name, disk.size());
    let r = (|| {
        if start > 0 {
            out.write_all(&TwoMg::header(disk.size()))?;
        }
        // A block that can't be read is a hole in the file, which is zeros.
        out.set_len(start + disk.size())?;
        let read = |first: u64, bytes: std::ops::Range<usize>| {
            let mut data = vec![0; bytes.len()];
            disk.raw(|b| b.read(first, &mut data))?;
            out.seek(SeekFrom::Start(start + bytes.start as u64))?;
            out.write_all(&data)
        };
        let bad = each(disk, blocks, read, |_, n| {
            progress.add(n as usize * HARD_DISK_SECTOR);
            Ok(())
        })?;
        Ok(bad)
    })();
    progress.end();
    let bad = r.map_err(|e: io::Error| {
        let _ = std::fs::remove_file(file);
        match e.kind() {
            io::ErrorKind::Interrupted => "Read aborted.".to_string(),
            _ => fail(disk, &e),
        }
    })?;
    if bad.is_empty() {
        return Ok(true);
    }
    println!("{}: {} of {blocks} sectors read", file.display(), blocks - bad.len() as u64);
    println!("Bad sectors (zero-filled): {}", list(&bad));
    Ok(false)
}

/// Writes an image file to the disk, then with `verify` compares them. A disk that is larger
/// keeps what is after the image. Returns false if any of it couldn't be written or isn't
/// the same.
pub fn write_disk(disk: &Arc<Disk>, file: &Path, yes: bool, verify: bool) -> Result<bool, String> {
    check_extension(disk, file)?;
    let shown = file.display();
    let mut data = std::fs::read(file).map_err(|e| format!("{shown}: {}", crate::text::os(&e)))?;
    if let Some(header) = TwoMg::parse(&data) {
        let h = header.map_err(|why| format!("{shown}: {why}"))?;
        let end = (h.start + h.len) as usize;
        if !h.prodos || end > data.len() {
            return Err(format!("{shown}: not a .{} file of a 3.5 inch or hard disk", image::two_mg_extension()));
        }
        data = data[h.start as usize..end].to_vec();
    }
    if data.is_empty() || !data.len().is_multiple_of(HARD_DISK_SECTOR) {
        return Err(format!("{shown}: size is not a multiple of {HARD_DISK_SECTOR} bytes"));
    }
    let name = floppy_name(disk);
    if data.len() as u64 > disk.size() {
        let most = disk.size();
        return Err(format!("{shown}: size must be a maximum of {most} bytes for {name}"));
    }
    let readable = check_writable(disk)?;
    if !yes && !files::ask(&format!("Overwrite {}?", describe(disk, readable)))? {
        println!("Cancelled.");
        return Ok(true);
    }
    let blocks = (data.len() / HARD_DISK_SECTOR) as u64;
    let mut progress = Progress::new(&name, data.len() as u64);
    let r = each(disk, blocks, |first, bytes| disk.raw(|b| b.write(first, &data[bytes])), |_, n| {
        progress.add(n as usize * HARD_DISK_SECTOR);
        Ok(())
    });
    progress.end();
    let bad = r.map_err(|e| match e.kind() {
        io::ErrorKind::Interrupted => format!("Write aborted. {name} partially written."),
        _ => with_state(fail(disk, &e), format!("{name} partially written.")),
    })?;
    if !bad.is_empty() {
        println!("{name}: {} of {blocks} sectors written", blocks - bad.len() as u64);
        println!("Bad sectors: {}", list(&bad));
    }
    let same = !verify || compare(disk, &name, &data)?;
    Ok(bad.is_empty() && same)
}

fn compare(disk: &Disk, name: &str, data: &[u8]) -> Result<bool, String> {
    let blocks = (data.len() / HARD_DISK_SECTOR) as u64;
    let mut status = Status::new();
    let mut differs = Vec::new();
    let read = |first: u64, bytes: std::ops::Range<usize>| {
        let mut got = vec![0; bytes.len()];
        disk.raw(|b| b.read(first, &mut got))?;
        let pairs = got.chunks(HARD_DISK_SECTOR).zip(data[bytes].chunks(HARD_DISK_SECTOR));
        differs.extend((first..).zip(pairs).filter(|(_, (a, b))| a != b).map(|(n, _)| n));
        Ok(())
    };
    let r = each(disk, blocks, read, |first, _| {
        status.show(format!("{name}: verifying {}%", first * 100 / blocks));
        Ok(())
    });
    status.end();
    let bad = r.map_err(|e| match e.kind() {
        io::ErrorKind::Interrupted => "Verify aborted.".to_string(),
        _ => fail(disk, &e),
    })?;
    println!("{name}: {}", if bad.is_empty() && differs.is_empty() { "passed" } else { "failed" });
    for (blocks, what) in [(&bad, "unreadable"), (&differs, "mismatch")] {
        if !blocks.is_empty() {
            println!("Sector{} {} {what}", if blocks.len() == 1 { "" } else { "s" }, list(blocks));
        }
    }
    Ok(bad.is_empty() && differs.is_empty())
}

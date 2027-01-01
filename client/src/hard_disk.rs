//! A hard disk's own list of bad blocks. A copy to the disk leaves them out and
//! marks them used in the new map of free blocks. Reading the disk leaves out those that
//! nothing on it uses.

use std::io;
use std::sync::{Arc, Mutex};

use crate::backend::{Backend, Ended};
use crate::disk::Disk;
use crate::fs::{self, BadBlocks, Place};
use crate::layout::{Layout, Track};

/// The blocks of a disk that a copy to it, or reading it, leaves out. None for any other disk.
#[derive(Default)]
pub struct Skipped {
    blocks: Vec<Place>,
    /// Those that have data on the disk it is a copy of.
    with_data: Vec<Place>,
}

impl Skipped {
    pub fn is_empty(&self) -> bool {
        self.blocks.is_empty()
    }

    /// The blocks left out on a track.
    pub fn on(&self, track: &Track) -> Vec<u32> {
        on(&self.blocks, track)
    }

    /// Those with data that isn't in the copy.
    pub fn lost_on(&self, track: &Track) -> Vec<u32> {
        on(&self.with_data, track)
    }
}

fn on(blocks: &[Place], track: &Track) -> Vec<u32> {
    blocks.iter().filter(|b| b.0 == track.number).map(|b| b.1 as u32).collect()
}

/// The list of a hard disk with layout `l`. None for any other disk.
fn open(disk: &Arc<Disk>, l: &Layout) -> io::Result<Option<Box<dyn BadBlocks>>> {
    fs::of(l).and_then(|d| d.medium()).map_or(Ok(None), |m| m.bad_blocks(disk, l))
}

/// The blocks a copy of `source` to `disk` leaves out. Both have layout `l`.
pub fn skipped(disk: &Arc<Disk>, source: &Arc<Disk>, l: &Layout) -> io::Result<Skipped> {
    let (Some(to), Some(from)) = (open(disk, l)?, open(source, l)?) else { return Ok(Skipped::default()) };
    let blocks = to.bad_blocks()?;
    let with_data = from.with_data(&blocks)?;
    Ok(Skipped { blocks, with_data })
}

/// The bad blocks in a disk's own list. None when a hard disk's list can't be read.
pub fn listed(disk: &Arc<Disk>, l: &Layout) -> Option<Skipped> {
    let Some(files) = open(disk, l).ok()? else { return Some(Skipped::default()) };
    let (blocks, list) = files.bad_block_list().ok()?;
    (!list.is_empty()).then_some(Skipped { blocks, with_data: Vec::new() })
}

/// Those that nothing on the disk uses. None of them when one is used, or the disk is too
/// damaged to tell, because finding which takes as long as reading the disk.
pub fn unused(disk: &Arc<Disk>, l: &Layout) -> Skipped {
    let listed = listed(disk, l).unwrap_or_default();
    if listed.is_empty() {
        return listed;
    }
    match open(disk, l).and_then(|files| files.expect("a hard disk's layout").are_unused(&listed.blocks)) {
        Ok(true) => listed,
        _ => Skipped::default(),
    }
}

/// Which of `listed` something on the disk uses. `data` is the disk's image, with zeros
/// for them. All of them when the image is too damaged to tell.
pub fn used(data: &[u8], l: &Layout, sector_size: usize, listed: &Skipped) -> Vec<Place> {
    let image = Arc::new(Disk::new(Box::new(Memory(Arc::new(Mutex::new(data.to_vec())), sector_size))));
    match open(&image, l).and_then(|files| files.expect("a hard disk's layout").used(&listed.blocks)) {
        Ok(used) => used,
        Err(_) => listed.blocks.clone(),
    }
}

/// Marks the blocks that were left out used in the map that was copied to `disk`, and
/// has the disk find the copy's directory.
pub fn finish(disk: &Arc<Disk>, source: &Arc<Disk>, l: &Layout, skipped: &Skipped) -> io::Result<()> {
    if let (Some(mut to), Some(from)) = (open(disk, l)?, open(source, l)?) {
        to.set_places(&from.first_sector()?)?;
        to.mark_used(&skipped.blocks)?;
    }
    Ok(())
}

/// An image in memory.
struct Memory(Arc<Mutex<Vec<u8>>>, usize);

impl Backend for Memory {
    fn source(&self) -> String {
        String::new()
    }

    fn sector_size(&self) -> usize {
        self.1
    }

    fn sector_count(&self) -> u64 {
        self.0.lock().unwrap().len() as u64 / self.1 as u64
    }

    fn max_sectors(&self) -> u32 {
        u32::MAX
    }

    fn read(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()> {
        let at = lba as usize * self.1;
        buf.copy_from_slice(&self.0.lock().unwrap()[at..at + buf.len()]);
        Ok(())
    }

    fn write(&mut self, lba: u64, buf: &[u8]) -> io::Result<()> {
        let at = lba as usize * self.1;
        self.0.lock().unwrap()[at..at + buf.len()].copy_from_slice(buf);
        Ok(())
    }

    fn ended(&self) -> Arc<Ended> {
        Arc::default()
    }
}

/// Has a disk find the directory of the image `data` that was written to it.
pub fn write_places(disk: &Arc<Disk>, l: &Layout, data: &[u8]) -> io::Result<()> {
    match open(disk, l)? {
        Some(mut to) => to.set_places(data),
        None => Ok(()),
    }
}

/// `data`, an image, as it is to be on `disk`, with the blocks to leave out. Its first
/// track is the one the disk has, but for the places of the directory.
pub fn fit(disk: &Arc<Disk>, l: &Layout, data: Vec<u8>) -> io::Result<(Vec<u8>, Skipped)> {
    let Some(to) = open(disk, l)? else { return Ok((data, Skipped::default())) };
    let own = to.first_sector()?;
    let shared = Arc::new(Mutex::new(data));
    let image = Arc::new(Disk::new(Box::new(Memory(shared.clone(), disk.sector_size()))));
    let skipped = skipped(disk, &image, l)?;
    let mut new = open(&image, l)?.expect("a hard disk's layout");
    new.keep_first_sector(own)?;
    new.mark_used(&skipped.blocks)?;
    let data = std::mem::take(&mut *shared.lock().unwrap());
    Ok((data, skipped))
}

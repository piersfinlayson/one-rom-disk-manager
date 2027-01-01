//! Empty Apple II disks.

use std::io;

use super::dos::DOS33;
use super::{Empty as Blocks, prodos};
use crate::backend::Fault;
use crate::codes::FORMAT_TRACK;
use crate::disk::Disk;
use crate::floppy::{Status, fail};
use crate::fs::options::{Fs, check_id};
use crate::fs::{DateStamp, Dos};
use crate::layout::apple::{self, VOLUME};
use crate::layout::Layout;
use crate::stop;
use crate::volume::{Empty, NotFormatted, Options, Volume, format_controlled, write_sectors};

/// The volume for a disk of any size, or for one with 13 sectors on a track.
pub fn empty(own: &dyn Dos, is_13: bool, o: &Options) -> Result<Blocks, String> {
    check_id(o.id, own)?;
    Fs::check(o.fs, own)?;
    let without_name = |empty| match o.name {
        Some(_) => Err("--name requires a ProDOS disk".to_string()),
        None => Ok(empty),
    };
    match o.fs {
        Some(fs) if is_13 => Err(format!("--fs {} requires a 16-sector disk", fs.0)),
        None if is_13 => without_name(Blocks::Dos32 { volume: VOLUME }),
        Some(DOS33) => without_name(Blocks::Dos33 { volume: VOLUME }),
        _ => {
            let name = prodos::new_name(o.name.unwrap_or("Empty")).map_err(|e| format!("--name: {e}"))?;
            Ok(Blocks::ProDos { name })
        }
    }
}

pub fn new(empty: Blocks) -> Volume {
    let name = match &empty {
        Blocks::ProDos { name } => name.clone(),
        Blocks::Dos33 { volume } | Blocks::Dos32 { volume } => volume.to_string(),
    };
    Volume::new_of(name, empty)
}

impl Empty for Blocks {
    fn id(&self) -> Option<Vec<u8>> {
        None
    }

    fn filesystem(&self) -> String {
        self.dos().name().to_string()
    }

    fn format(&self, disk: &Disk, layout: &Layout, _: &str) -> Result<(), String> {
        let volume = match self {
            Blocks::Dos33 { volume } | Blocks::Dos32 { volume } => *volume,
            Blocks::ProDos { .. } => VOLUME,
        };
        let set = disk.raw(|b| {
            b.set_layout(layout.clone());
            Ok(())
        });
        set.map_err(|e| fail(disk, &e))?;
        format_controlled(disk, layout, &apple_volume(layout, self), [0, volume])
    }

    fn write(&self, disk: &Disk, layout: &Layout) -> Result<(), String> {
        write_apple(disk, self.sectors(true, (layout.sectors() / 2) as u16, DateStamp::now()))
    }

    fn before_test(&self, disk: &Disk, layout: &Layout, _: &str) -> Result<Vec<usize>, NotFormatted> {
        match layout.kind == apple::SIXTEEN && disk.supports(FORMAT_TRACK) {
            true => format_apple_for_test(disk, layout).map_err(NotFormatted::Stopped),
            false => Ok(Vec::new()),
        }
    }

    fn can_test(&self, _: &Layout, _: &[usize]) -> bool {
        true
    }

    fn write_after_test(&self, disk: &Disk, layout: &Layout) -> Result<(), String> {
        self.write(disk, layout)
    }
}

/// Writes an empty ProDOS volume to a disk of 512-byte blocks.
pub fn write_blocks(disk: &Disk, empty: &Blocks) -> Result<(), String> {
    let total = (disk.size() / prodos::BLOCK as u64).min(u16::MAX as u64) as u16;
    write_apple(disk, empty.sectors(false, total, DateStamp::now()))
}

/// Every sector of an empty Apple II disk.
fn apple_volume(layout: &Layout, empty: &Blocks) -> Vec<u8> {
    let size = apple::SECTOR_SIZE;
    let mut image = vec![0; layout.bytes() as usize];
    for (n, data) in empty.sectors(true, (layout.sectors() / 2) as u16, DateStamp::now()) {
        image[n as usize * size..][..size].copy_from_slice(&data);
    }
    image
}

/// Writes sectors, those that follow each other together.
fn write_apple(disk: &Disk, sectors: Vec<(u64, Vec<u8>)>) -> Result<(), String> {
    let mut runs: Vec<(u64, Vec<u8>)> = Vec::new();
    for (n, data) in sectors {
        match runs.last_mut() {
            Some((first, run)) if *first + (run.len() / data.len()) as u64 == n => run.extend(data),
            _ => runs.push((n, data)),
        }
    }
    write_sectors(disk, runs)
}

/// Formats every track of an Apple II disk for a test. Returns those that failed, counted
/// from 0 in the layout.
fn format_apple_for_test(disk: &Disk, layout: &Layout) -> io::Result<Vec<usize>> {
    let mut status = Status::new();
    let mut bad = Vec::new();
    let tracks = layout.tracks();
    disk.raw(|b| {
        b.set_layout(layout.clone());
        Ok(())
    })?;
    let r = tracks.iter().enumerate().try_for_each(|(n, track)| {
        stop::check()?;
        status.show(format!("Writing: {}%", n * 100 / tracks.len()));
        match disk.raw(|b| b.format_track(track, [0, VOLUME])) {
            Err(e) if matches!(Fault::of(&e), Some(Fault::Drive { .. })) => {
                bad.push(n);
                Ok(())
            }
            r => r,
        }
    });
    status.end();
    r.map(|()| bad)
}

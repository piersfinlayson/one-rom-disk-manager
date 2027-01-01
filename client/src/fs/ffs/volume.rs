//! Empty AmigaDOS volumes on floppy disks.

use super::dos::OFS;
use super::empty::{DOS3, Empty as Blocks};
use super::{hard_disk, types};
use crate::disk::Disk;
use crate::floppy::Status;
use crate::fs::DateStamp;
use crate::fs::options::Fs;
use crate::layout::Layout;
use crate::layout::amiga::SECTOR_SIZE;
use crate::volume::{Empty, NotFormatted, Volume, format_controlled, write_used_tracks};

pub const DOS0: u32 = 0x444F_5300;

#[derive(Debug)]
struct AmigaVolume {
    label: Vec<u8>,
    dos_type: u32,
}

pub fn dos_type(fs: Fs) -> u32 {
    if fs == OFS { DOS0 } else { DOS3 }
}

pub fn new(name: &str, fs: Fs) -> Result<Volume, String> {
    let label = hard_disk::volume_label(name)?;
    Ok(Volume::new_of(name.to_string(), AmigaVolume { label, dos_type: dos_type(fs) }))
}

impl AmigaVolume {
    fn image(&self, layout: &Layout) -> Vec<u8> {
        empty_volume(layout.sectors() as u32, self.dos_type, &self.label, DateStamp::now())
    }
}

impl Empty for AmigaVolume {
    fn id(&self) -> Option<Vec<u8>> {
        None
    }

    fn filesystem(&self) -> String {
        types::describe(self.dos_type)
    }

    fn format(&self, disk: &Disk, layout: &Layout, _: &str) -> Result<(), String> {
        format_controlled(disk, layout, &self.image(layout), [0; 2])
    }

    fn write(&self, disk: &Disk, layout: &Layout) -> Result<(), String> {
        let mut status = Status::new();
        let r = write_used_tracks(disk, layout, &self.image(layout), |n, of| {
            status.show(format!("Writing: {}%", n * 100 / of));
            Ok(())
        });
        if r.is_ok() {
            status.show("Writing: 100%".to_string());
        }
        status.end();
        r
    }

    fn before_test(&self, _: &Disk, _: &Layout, _: &str) -> Result<Vec<usize>, NotFormatted> {
        Ok(Vec::new())
    }

    fn can_test(&self, _: &Layout, _: &[usize]) -> bool {
        true
    }

    fn write_after_test(&self, disk: &Disk, layout: &Layout) -> Result<(), String> {
        self.write(disk, layout)
    }
}

/// The sectors of an empty AmigaDOS volume of `blocks` blocks.
pub fn empty_volume(blocks: u32, dos_type: u32, label: &[u8], time: DateStamp) -> Vec<u8> {
    let e = Blocks::new(blocks);
    let mut image = vec![0u8; blocks as usize * SECTOR_SIZE];
    let mut put = |n: u32, data: &[u8]| {
        let at = n as usize * SECTOR_SIZE;
        image[at..at + data.len()].copy_from_slice(data);
    };
    put(0, &e.boot_block(dos_type));
    put(e.root(), &e.root_block(label, time));
    for n in e.bitmap_blocks() {
        put(n, &e.bitmap_block(n));
    }
    image
}

//! Apple II 5.25 inch disks, in the order of their DOS's sectors, which is that of a DSK
//! or a D13 file.

use super::{Layout, Track};

pub const SECTOR_SIZE: usize = 256;
pub const SECTORS: usize = 16;
const TRACKS: u16 = 35;

/// The volume number of a disk that DOS 3.3 formats, unless its user chose another.
pub const VOLUME: u8 = 254;

/// A disk formatted by DOS 3.3 or ProDOS.
pub const SIXTEEN: &str = "16-sector";

/// A disk formatted by an earlier DOS, for example DOS 3.2.
pub const THIRTEEN: &str = "13-sector";

/// The number in the header on the disk of each DOS 3.3 sector.
const HEADERS: [u8; SECTORS] = [0, 13, 11, 9, 7, 5, 3, 1, 14, 12, 10, 8, 6, 4, 2, 15];

/// The DOS 3.3 sector at each place on a track of a PO file, which is in the order of
/// ProDOS's blocks.
pub const PRODOS_ORDER: [u8; SECTORS] = [0, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 15];

pub fn sixteen() -> Layout {
    let track = |n| Track { headers: Some(&HEADERS), ..Track::new(n, None, SECTORS as u32, SECTOR_SIZE) };
    Layout::new(SIXTEEN, (0..TRACKS).map(track))
}

/// The numbers in the headers of a 13-sector disk are the ones its DOS uses.
const HEADERS_13: [u8; 13] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];

pub fn thirteen() -> Layout {
    let sectors = HEADERS_13.len() as u32;
    Layout::new(THIRTEEN, (0..TRACKS).map(|n| Track { headers: Some(&HEADERS_13), ..Track::new(n, None, sectors, SECTOR_SIZE) }))
}

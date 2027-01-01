//! AmigaDOS floppy disks: 80 cylinders of two sides, in the order of an ADF.

use super::{Layout, Track};

pub const SECTOR_SIZE: usize = 512;

const CYLINDERS: u16 = 80;

pub const DD: &str = "DD";
pub const HD: &str = "HD";

fn layout(kind: &'static str, sectors: u32) -> Layout {
    let tracks = (0..CYLINDERS).flat_map(|c| [0, 1].map(|side| Track::new(c, Some(side), sectors, SECTOR_SIZE)));
    Layout::new(kind, tracks)
}

pub fn dd() -> Layout {
    layout(DD, 11)
}

pub fn hd() -> Layout {
    layout(HD, 22)
}

/// The layout of an image of `bytes` bytes. None when no floppy disk is that
/// size.
pub fn of_size(bytes: u64) -> Option<Layout> {
    [dd(), hd()].into_iter().find(|l| l.bytes() == bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizes() {
        assert_eq!((dd().sectors(), dd().bytes()), (1760, 901_120));
        assert_eq!((hd().sectors(), hd().bytes()), (3520, 1_802_240));
        assert_eq!(of_size(901_120), Some(dd()));
        assert_eq!(of_size(1_802_240), Some(hd()));
        assert_eq!(of_size(174_848), None);
    }

    /// Sector 1234 of an ADF, worked out by hand: 1234 = 112 x 11 + 2, and
    /// track 112 is cylinder 56 side 0.
    #[test]
    fn sectors_are_in_adf_order() {
        let l = dd();
        let (t, sector) = l.find(1234).unwrap();
        assert_eq!((t.number, t.side, sector), (56, Some(0), 2));
        assert_eq!(l.find(1759).unwrap().0.name(), "79 side 1");
    }
}

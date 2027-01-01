//! An empty Fast File System volume with 512-byte blocks.
//!
//! Block numbers are counted from the start of the partition. Blocks 0 and 1
//! are the boot block. The root block is midway through the partition and the
//! bitmap extension blocks, then the bitmap blocks, follow it. A bitmap bit is
//! set for a free block. Bits past the end of the partition are clear.

use std::ops::Range;

use crate::layout::amiga::SECTOR_SIZE;
use crate::fs::DateStamp;
use crate::longs::{checksum, put};
use super::rdb::Block;

pub const DOS3: u32 = 0x444F_5303;

const LONGS: u32 = SECTOR_SIZE as u32 / 4;
const RESERVED: u32 = 2;
const ROOT_BITMAPS: u32 = 25;
const BITS_PER_BITMAP: u32 = (LONGS - 1) * 32;

/// Where the blocks of an empty volume go.
#[derive(Debug)]
pub struct Empty {
    blocks: u32,
    root: u32,
    extensions: u32,
    bitmaps: u32,
}

impl Empty {
    /// `blocks` is the partition's size and at least 4.
    pub fn new(blocks: u32) -> Self {
        let bitmaps = (blocks - RESERVED).div_ceil(BITS_PER_BITMAP);
        Self {
            blocks,
            root: (RESERVED + blocks - 1) / 2,
            extensions: bitmaps.saturating_sub(ROOT_BITMAPS).div_ceil(LONGS - 1),
            bitmaps,
        }
    }

    pub fn root(&self) -> u32 {
        self.root
    }

    /// The bitmap extension blocks then the bitmap blocks.
    pub fn bitmap_blocks(&self) -> Range<u32> {
        self.root + 1..self.root + 1 + self.extensions + self.bitmaps
    }

    fn bitmap(&self, i: u32) -> u32 {
        self.root + 1 + self.extensions + i
    }

    pub fn boot_block(&self, dos_type: u32) -> [u8; 2 * SECTOR_SIZE] {
        let mut b = [0u8; 2 * SECTOR_SIZE];
        put(&mut b, 0, dos_type);
        put(&mut b, 2, self.root);
        b
    }

    pub fn root_block(&self, name: &[u8], time: DateStamp) -> Block {
        let mut b = [0u8; SECTOR_SIZE];
        put(&mut b, 0, 2);
        put(&mut b, 3, LONGS - 56);
        let at = |back: u32| (LONGS - back) as usize;
        put(&mut b, at(50), 0xFFFF_FFFF);
        for i in 0..self.bitmaps.min(ROOT_BITMAPS) {
            put(&mut b, at(49) + i as usize, self.bitmap(i));
        }
        if self.extensions > 0 {
            put(&mut b, at(24), self.root + 1);
        }
        for back in [23, 10, 7] {
            put(&mut b, at(back), time.days);
            put(&mut b, at(back) + 1, time.minutes);
            put(&mut b, at(back) + 2, time.ticks);
        }
        let n = at(20) * 4;
        b[n] = name.len() as u8;
        b[n + 1..n + 1 + name.len()].copy_from_slice(name);
        put(&mut b, at(1), 1);
        checksum(&mut b, LONGS as usize, 5);
        b
    }

    /// Block `n` of `bitmap_blocks()`.
    pub fn bitmap_block(&self, n: u32) -> Block {
        let mut b = [0u8; SECTOR_SIZE];
        let i = n - self.root - 1;
        if i < self.extensions {
            let first = ROOT_BITMAPS + i * (LONGS - 1);
            let last = (first + LONGS - 1).min(self.bitmaps);
            for (l, j) in (first..last).enumerate() {
                put(&mut b, l, self.bitmap(j));
            }
            if i + 1 < self.extensions {
                put(&mut b, LONGS as usize - 1, n + 1);
            }
            return b;
        }
        let first_bit = (i - self.extensions) as u64 * BITS_PER_BITMAP as u64;
        let used = self.root - RESERVED..self.bitmap_blocks().end - RESERVED;
        let end = self.blocks - RESERVED;
        for l in 1..LONGS {
            let s = first_bit + (l as u64 - 1) * 32;
            let free = mask(s, 0, used.start) | mask(s, used.end, end);
            put(&mut b, l as usize, free);
        }
        checksum(&mut b, LONGS as usize, 0);
        b
    }
}

/// Bits of the long with bits `s` to `s + 31` that lie in `lo..hi`.
fn mask(s: u64, lo: u32, hi: u32) -> u32 {
    let lo = (lo as u64).clamp(s, s + 32) - s;
    let hi = (hi as u64).clamp(s, s + 32) - s;
    let ones = |n: u64| if n == 32 { u32::MAX } else { (1u32 << n) - 1 };
    ones(hi) & !ones(lo)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mask_covers_range() {
        assert_eq!(mask(0, 0, 32), u32::MAX);
        assert_eq!(mask(32, 0, 32), 0);
        assert_eq!(mask(32, 34, 40), 0b1111_1100);
        assert_eq!(mask(64, 0, 70), 0b11_1111);
        assert_eq!(mask(64, 90, 200), 0xFFFF_FFFF << 26);
    }
}

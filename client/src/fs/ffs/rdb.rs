//! Rigid Disk Block: the RDSK block at block 0 and one PART block at block 1.
//! The layout is `devices/hardblocks.h` in the Amiga NDK.

use std::io;

use crate::layout::amiga::SECTOR_SIZE;
use crate::disk::Disk;
use crate::longs::{checksum, get, put, sum};

pub type Block = [u8; SECTOR_SIZE];

pub const RDSK_BLOCK: u32 = 0;
pub const PART_BLOCK: u32 = 1;

const NONE: u32 = 0xFFFF_FFFF;
const HOST_ID: u32 = 7;
const SUMMED_LONGS: u32 = 64;

/// Bytes kept at the start of the drive for the RDB and any filesystem drivers
/// stored with it.
const RDB_BYTES: u64 = 512 * 1024;

/// Most cylinders a geometry has before heads are doubled.
const MAX_CYLINDERS: u64 = 65535;

/// The drive's layout in cylinders. A cylinder is `heads * sectors` blocks.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Geometry {
    pub cylinders: u32,
    pub heads: u32,
    pub sectors: u32,
    /// Cylinders kept for the RDB, from cylinder 0.
    pub rdb_cylinders: u32,
}

impl Geometry {
    /// 32 sectors a track, with heads doubled from 1 until the drive has at
    /// most 65535 cylinders. Sectors past the last complete cylinder aren't
    /// used. `None` if the drive is too small for the RDB and a partition.
    pub fn for_sectors(sectors: u64) -> Option<Self> {
        let sectors = sectors.min(u32::MAX as u64);
        let mut heads = 1u64;
        let mut cylinders = sectors / 32;
        while cylinders > MAX_CYLINDERS {
            heads *= 2;
            cylinders = sectors / (32 * heads);
        }
        let cylinder_bytes = 32 * heads * SECTOR_SIZE as u64;
        let rdb_cylinders = RDB_BYTES.div_ceil(cylinder_bytes).min(cylinders / 16).max(1);
        if cylinders <= rdb_cylinders {
            return None;
        }
        Some(Self {
            cylinders: cylinders as u32,
            heads: heads as u32,
            sectors: 32,
            rdb_cylinders: rdb_cylinders as u32,
        })
    }

    pub fn cylinder_blocks(&self) -> u32 {
        self.heads * self.sectors
    }
}

/// A partition, from `low_cylinder` to `high_cylinder` inclusive.
pub struct Partition {
    pub name: &'static str,
    pub low_cylinder: u32,
    pub high_cylinder: u32,
    pub dos_type: u32,
    pub bootable: bool,
}

impl Partition {
    pub fn first_block(&self, geo: &Geometry) -> u32 {
        self.low_cylinder * geo.cylinder_blocks()
    }

    pub fn blocks(&self, geo: &Geometry) -> u32 {
        (self.high_cylinder - self.low_cylinder + 1) * geo.cylinder_blocks()
    }
}

/// The RDB as read from a disk.
pub struct Rdb {
    pub cylinders: u32,
    pub heads: u32,
    pub sectors: u32,
    pub partitions: Vec<PartBlock>,
}

/// A partition, as its PART block defines it.
#[derive(Clone)]
pub struct PartBlock {
    pub name: String,
    pub bootable: bool,
    pub low_cylinder: u32,
    pub high_cylinder: u32,
    pub heads: u32,
    pub sectors: u32,
    pub sector_size: u32,
    pub sectors_per_block: u32,
    pub reserved: u32,
    pub dos_type: u32,
}

impl PartBlock {
    fn cylinder_bytes(&self) -> u64 {
        self.heads as u64 * self.sectors as u64 * self.sector_size as u64
    }

    pub fn first_byte(&self) -> u64 {
        self.low_cylinder as u64 * self.cylinder_bytes()
    }

    pub fn bytes(&self) -> u64 {
        (self.high_cylinder - self.low_cylinder + 1) as u64 * self.cylinder_bytes()
    }

    pub fn block_size(&self) -> u32 {
        self.sector_size * self.sectors_per_block
    }
}

fn damaged(what: String) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, what)
}

/// Reads block `n` and checks its ID and checksum.
fn read_block(disk: &Disk, n: u32, id: &[u8; 4]) -> io::Result<Option<Vec<u8>>> {
    let b = disk.read(n as u64 * SECTOR_SIZE as u64, SECTOR_SIZE)?;
    if b.len() < SECTOR_SIZE || &b[..4] != id {
        return Ok(None);
    }
    let longs = (get(&b, 1) as usize).clamp(1, SECTOR_SIZE / 4);
    Ok((sum(&b, longs) == 0).then_some(b))
}

impl Rdb {
    /// Searches the first 16 blocks for the RDB. `None` if there isn't one.
    pub fn read(disk: &Disk) -> io::Result<Option<Self>> {
        let mut found = None;
        for n in 0..16 {
            if let Some(b) = read_block(disk, n, b"RDSK")? {
                found = Some(b);
                break;
            }
        }
        let Some(r) = found else { return Ok(None) };
        if get(&r, 4) as usize != SECTOR_SIZE {
            return Err(damaged(format!("partition table has {}-byte blocks", get(&r, 4))));
        }
        let mut partitions = Vec::new();
        let mut next = get(&r, 7);
        while next != NONE {
            if partitions.len() == 64 {
                return Err(damaged("partition table loops".into()));
            }
            let b = read_block(disk, next, b"PART")?
                .ok_or_else(|| damaged(format!("partition table block {next} is damaged")))?;
            let name_len = (b[36] as usize).min(31);
            let env = get(&b, 32);
            let p = PartBlock {
                name: b[37..37 + name_len].iter().map(|&c| c as char).collect(),
                bootable: get(&b, 5) & 1 != 0,
                low_cylinder: get(&b, 41),
                high_cylinder: get(&b, 42),
                heads: get(&b, 35),
                sectors: get(&b, 37),
                sector_size: get(&b, 33) * 4,
                sectors_per_block: get(&b, 36),
                reserved: get(&b, 38),
                dos_type: if env >= 16 { get(&b, 48) } else { 0x444F_5300 },
            };
            if p.heads == 0
                || p.sectors == 0
                || p.sector_size == 0
                || p.sectors_per_block == 0
                || p.high_cylinder < p.low_cylinder
            {
                return Err(damaged(format!("partition {} is damaged", p.name)));
            }
            partitions.push(p);
            next = get(&b, 4);
        }
        Ok(Some(Self {
            cylinders: get(&r, 16),
            heads: get(&r, 18),
            sectors: get(&r, 17),
            partitions,
        }))
    }
}

pub fn rdsk(geo: &Geometry) -> Block {
    let mut b = [0u8; SECTOR_SIZE];
    put(&mut b, 0, u32::from_be_bytes(*b"RDSK"));
    put(&mut b, 1, SUMMED_LONGS);
    put(&mut b, 3, HOST_ID);
    put(&mut b, 4, SECTOR_SIZE as u32);
    // Last disk, last LUN, last target ID.
    put(&mut b, 5, 0x07);
    put(&mut b, 6, NONE);
    put(&mut b, 7, PART_BLOCK);
    put(&mut b, 8, NONE);
    put(&mut b, 9, NONE);
    for i in 10..16 {
        put(&mut b, i, NONE);
    }
    put(&mut b, 16, geo.cylinders);
    put(&mut b, 17, geo.sectors);
    put(&mut b, 18, geo.heads);
    put(&mut b, 19, 1);
    put(&mut b, 20, geo.cylinders);
    put(&mut b, 24, geo.cylinders);
    put(&mut b, 25, geo.cylinders);
    put(&mut b, 26, 3);
    put(&mut b, 33, geo.rdb_cylinders * geo.cylinder_blocks() - 1);
    put(&mut b, 34, geo.rdb_cylinders);
    put(&mut b, 35, geo.cylinders - 1);
    put(&mut b, 36, geo.cylinder_blocks());
    put(&mut b, 38, PART_BLOCK);
    checksum(&mut b, SUMMED_LONGS as usize, 2);
    b
}

pub fn part(geo: &Geometry, p: &Partition) -> Block {
    let mut b = [0u8; SECTOR_SIZE];
    put(&mut b, 0, u32::from_be_bytes(*b"PART"));
    put(&mut b, 1, SUMMED_LONGS);
    put(&mut b, 3, HOST_ID);
    put(&mut b, 4, NONE);
    put(&mut b, 5, p.bootable as u32);
    b[36] = p.name.len() as u8;
    b[37..37 + p.name.len()].copy_from_slice(p.name.as_bytes());
    // DosEnvec, as far as de_DosType.
    put(&mut b, 32, 16);
    put(&mut b, 33, SECTOR_SIZE as u32 / 4);
    put(&mut b, 35, geo.heads);
    put(&mut b, 36, 1);
    put(&mut b, 37, geo.sectors);
    put(&mut b, 38, 2);
    put(&mut b, 41, p.low_cylinder);
    put(&mut b, 42, p.high_cylinder);
    put(&mut b, 43, 30);
    // 255 sectors, the MaxTransfer usual for IDE drives on the A600.
    put(&mut b, 45, 0x1FE00);
    put(&mut b, 46, 0x7FFF_FFFE);
    put(&mut b, 48, p.dos_type);
    checksum(&mut b, SUMMED_LONGS as usize, 2);
    b
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn geometry_matches_rdbtool() {
        let g = Geometry::for_sectors(7_744_512).unwrap();
        assert_eq!((g.cylinders, g.heads, g.sectors), (60504, 4, 32));
        assert_eq!(g.rdb_cylinders, 8);
    }

    #[test]
    fn geometry_keeps_cylinders_below_65536() {
        for sectors in [1u64 << 20, 1 << 25, (1 << 32) - 1, 1 << 40] {
            let g = Geometry::for_sectors(sectors).unwrap();
            assert!(g.cylinders <= 65535);
            assert!(g.cylinders as u64 * g.cylinder_blocks() as u64 <= sectors);
        }
    }

    #[test]
    fn geometry_fails_for_tiny_drive() {
        assert_eq!(Geometry::for_sectors(32), None);
        assert!(Geometry::for_sectors(64).is_some());
    }
}

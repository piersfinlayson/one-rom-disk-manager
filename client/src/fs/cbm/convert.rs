//! Convert files, the form a GEOS file has outside a GEOS disk.
//!
//! A Convert file is blocks of 254 bytes, the contents of a disk sector. The
//! first has the file's directory entry and a signature. The second has its
//! icon and description. For a file of records the third has each record's
//! size, in the form (sectors, index of the last byte in the last sector). The
//! contents follow. Each record but the last is padded to the end of a block.
//!
//! The form is the one in Peter Schepers's CVT.TXT. That doesn't have the
//! padding, which is what GEOS's Convert 2.5 does. It links each record's last
//! sector to the next record's first, so what follows the record in the sector
//! is in the file. Here the padding is 0.

use super::Attributes;
use super::files::{ENTRY, NAME, attributes};
use super::names;

/// Bytes of a sector after its link.
pub const BLOCK: usize = 254;

/// The parts of a directory entry in the first block. An entry's first two
/// bytes are the directory sector's link.
const ENTRY_END: usize = ENTRY - 2;

const SIGNATURE: &[u8] = b" formatted GEOS file V1.0";

/// The first block, for a file with the directory entry `entry`.
pub fn first_block(entry: &[u8; ENTRY]) -> [u8; BLOCK] {
    let mut b = [0; BLOCK];
    b[..ENTRY_END].copy_from_slice(&entry[2..]);
    // The places of its parts on the disk it was on.
    b[1..3].fill(0);
    b[0x13..0x15].fill(0);
    b[ENTRY_END..][..3].copy_from_slice(b"PRG");
    b[ENTRY_END + 3..][..SIGNATURE.len()].copy_from_slice(SIGNATURE);
    b
}

/// The directory entry in a Convert file's first block. None if it isn't one.
pub fn entry(first_block: &[u8]) -> Option<[u8; ENTRY]> {
    let kind = first_block.get(ENTRY_END..ENTRY_END + 3)?;
    let signature = first_block.get(ENTRY_END + 3..)?;
    if !matches!(kind, b"PRG" | b"SEQ") || !signature.starts_with(SIGNATURE) {
        return None;
    }
    let mut e = [0; ENTRY];
    e[2..].copy_from_slice(&first_block[..ENTRY_END]);
    // Only a file on a disk has a place for its icon. The file type of a GEOS
    // file is never 0.
    e[0x15] = 1;
    attributes(&e).geos.is_some().then_some(e)
}

/// The name and attributes of the file in a Convert file, from its first
/// block. None if it isn't one.
pub fn file(first_block: &[u8]) -> Option<(String, Attributes)> {
    let e = entry(first_block)?;
    Some((names::text(names::unpadded(&e[NAME])), attributes(&e)))
}

//! The filesystems an Amiga's partition can have, by DOS type.

use std::io;

use crate::fs::{Device, Filesystem};

type Open = fn(Device) -> io::Result<Box<dyn Filesystem>>;

struct Known {
    dos_type: [u8; 4],
    name: &'static str,
    open: Option<Open>,
}

const KNOWN: &[Known] = &[
    Known { dos_type: *b"DOS\x00", name: "OFS", open: Some(super::open) },
    Known { dos_type: *b"DOS\x01", name: "FFS", open: Some(super::open) },
    Known { dos_type: *b"DOS\x02", name: "OFS international", open: Some(super::open) },
    Known { dos_type: *b"DOS\x03", name: "FFS international", open: Some(super::open) },
    Known { dos_type: *b"DOS\x04", name: "OFS directory cache", open: None },
    Known { dos_type: *b"DOS\x05", name: "FFS directory cache", open: None },
    Known { dos_type: *b"DOS\x06", name: "OFS long names", open: None },
    Known { dos_type: *b"DOS\x07", name: "FFS long names", open: None },
    Known { dos_type: *b"PFS\x01", name: "PFS", open: None },
    Known { dos_type: *b"PFS\x02", name: "PFS2", open: None },
    Known { dos_type: *b"PFS\x03", name: "PFS3", open: None },
    Known { dos_type: *b"PDS\x03", name: "PFS3", open: None },
    Known { dos_type: *b"SFS\x00", name: "SFS", open: None },
    Known { dos_type: *b"SFS\x02", name: "SFS", open: None },
];

/// The DOS type as AmigaDOS writes it, for example `DOS\3`.
pub fn tag(dos_type: u32) -> String {
    dos_type
        .to_be_bytes()
        .iter()
        .map(|&c| match c {
            0..=9 => format!("\\{c}"),
            0x21..=0x7E => (c as char).to_string(),
            _ => format!("\\x{c:02x}"),
        })
        .collect()
}

/// The filesystem's name and DOS type, for example `FFS international (DOS\3)`.
pub fn describe(dos_type: u32) -> String {
    match KNOWN.iter().find(|k| u32::from_be_bytes(k.dos_type) == dos_type) {
        Some(k) => format!("{} ({})", k.name, tag(dos_type)),
        None => format!("unknown filesystem ({})", tag(dos_type)),
    }
}

pub fn open(dev: Device, dos_type: u32) -> io::Result<Box<dyn Filesystem>> {
    match KNOWN.iter().find(|k| u32::from_be_bytes(k.dos_type) == dos_type) {
        Some(Known { open: Some(open), .. }) => open(dev),
        _ => Err(io::Error::new(
            io::ErrorKind::Unsupported,
            format!("{} isn't supported", describe(dos_type)),
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_dos_types() {
        assert_eq!(describe(0x444F_5303), "FFS international (DOS\\3)");
        assert_eq!(describe(0x5046_5303), "PFS3 (PFS\\3)");
        assert_eq!(describe(0x4241_4400), "unknown filesystem (BAD\\0)");
    }
}

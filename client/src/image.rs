//! Disk image formats, selected by the file's extension.

use std::path::Path;

use crate::drive;
use crate::fs::apple::is_in_prodos_order;
use crate::layout::{HARD_DISK_SECTOR, Layout, amiga, apple, commodore};
use crate::layout::commodore::named;
use crate::text;

/// The byte an image with an error for each sector has for one without.
pub const NO_ERROR: u8 = 1;

/// A format with a disk's sectors in the layout's order.
#[derive(Debug, PartialEq)]
pub struct Format {
    /// Its name in messages, for example `ADF`.
    pub name: &'static str,
    pub extension: &'static str,
    layouts: &'static [fn() -> Layout],
    /// The layouts of larger images that aren't of the drive's own disk.
    larger: &'static [fn() -> Layout],
    /// Bytes for each sector that can follow the sectors. A D64 can have the
    /// error the drive returned for each.
    extra: usize,
    /// The layout's sector at each place on a track of the image, for a format with
    /// another order.
    order: Option<&'static [u8; 16]>,
    /// Whether it has the blocks of a drive of blocks, whatever its size.
    blocks: bool,
    /// Whether the file starts with a 2MG header.
    two_mg: bool,
}

static FORMATS: &[Format] = &[
    Format {
        name: "ADF",
        extension: "adf",
        layouts: &[amiga::dd, amiga::hd],
        larger: &[],
        extra: 0,
        order: None,
        blocks: false,
        two_mg: false,
    },
    Format {
        name: "D64",
        extension: "d64",
        layouts: &[|| named("1541")],
        larger: &[commodore::d1541_40],
        extra: 1,
        order: None,
        blocks: false,
        two_mg: false,
    },
    Format {
        name: "D67",
        extension: "d67",
        layouts: &[|| named("2040")],
        larger: &[],
        extra: 0,
        order: None,
        blocks: false,
        two_mg: false,
    },
    Format {
        name: "D71",
        extension: "d71",
        layouts: &[|| named("1571")],
        larger: &[],
        extra: 1,
        order: None,
        blocks: false,
        two_mg: false,
    },
    Format {
        name: "D80",
        extension: "d80",
        layouts: &[|| named("8050")],
        larger: &[],
        extra: 0,
        order: None,
        blocks: false,
        two_mg: false,
    },
    Format {
        name: "D81",
        extension: "d81",
        layouts: &[|| named("1581")],
        larger: &[],
        extra: 1,
        order: None,
        blocks: false,
        two_mg: false,
    },
    Format {
        name: "D82",
        extension: "d82",
        layouts: &[|| named("8250")],
        larger: &[],
        extra: 0,
        order: None,
        blocks: false,
        two_mg: false,
    },
    Format {
        name: "D90",
        extension: "d90",
        layouts: &[|| named("D9060"), || named("D9090")],
        larger: &[],
        extra: 0,
        order: None,
        blocks: false,
        two_mg: false,
    },
    Format {
        name: "DSK",
        extension: "dsk",
        layouts: &[apple::sixteen],
        larger: &[],
        extra: 0,
        order: None,
        blocks: false,
        two_mg: false,
    },
    Format {
        name: "DO",
        extension: "do",
        layouts: &[apple::sixteen],
        larger: &[],
        extra: 0,
        order: None,
        blocks: false,
        two_mg: false,
    },
    Format {
        name: "PO",
        extension: "po",
        layouts: &[apple::sixteen],
        larger: &[],
        extra: 0,
        order: Some(&apple::PRODOS_ORDER),
        blocks: true,
        two_mg: false,
    },
    Format {
        name: "D13",
        extension: "d13",
        layouts: &[apple::thirteen],
        larger: &[],
        extra: 0,
        order: None,
        blocks: false,
        two_mg: false,
    },
    Format {
        name: "HDV",
        extension: "hdv",
        layouts: &[],
        larger: &[],
        extra: 0,
        order: None,
        blocks: true,
        two_mg: false,
    },
    Format {
        name: "2MG",
        extension: "2mg",
        layouts: &[],
        larger: &[],
        extra: 0,
        order: None,
        blocks: true,
        two_mg: true,
    },
];

/// The format `file`'s extension selects, of those for disks with tracks or of one size.
pub fn for_file(file: &Path) -> Option<&'static Format> {
    with_extension(file).filter(|f| !f.layouts.is_empty())
}

/// The disk in a 2MG file, from the file's header.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TwoMg {
    /// The place of the disk's data in the file, and its length.
    pub start: u64,
    pub len: u64,
    /// Whether the data are in the order of ProDOS's blocks. Otherwise they are in DOS 3.3's.
    pub prodos: bool,
}

impl TwoMg {
    pub const HEADER: usize = 64;
    const MAGIC: &[u8] = b"2IMG";

    /// None for a file that isn't one. Fails for a NIB one.
    pub fn parse(b: &[u8]) -> Option<Result<Self, &'static str>> {
        if b.len() < Self::HEADER || !b.starts_with(Self::MAGIC) {
            return None;
        }
        let long = |at: usize| u32::from_le_bytes(b[at..at + 4].try_into().expect("4 bytes")) as u64;
        let len = if long(28) == 0 { long(20) * HARD_DISK_SECTOR as u64 } else { long(28) };
        Some(match long(12) {
            order @ (0 | 1) => Ok(Self { start: long(24), len, prodos: order == 1 }),
            _ => Err("NIB .2mg files aren't supported"),
        })
    }

    /// The start of a file for a disk of `len` bytes in the order of ProDOS's blocks.
    pub fn header(len: u64) -> [u8; Self::HEADER] {
        const VERSION: u16 = 1;
        let mut b = [0; Self::HEADER];
        b[..4].copy_from_slice(Self::MAGIC);
        b[4..8].copy_from_slice(b"ORDM");
        b[8..10].copy_from_slice(&(Self::HEADER as u16).to_le_bytes());
        b[10..12].copy_from_slice(&VERSION.to_le_bytes());
        let blocks = (len / HARD_DISK_SECTOR as u64) as u32;
        for (at, value) in [(12, 1), (20, blocks), (24, Self::HEADER as u32), (28, len as u32)] {
            b[at..at + 4].copy_from_slice(&u32::to_le_bytes(value));
        }
        b
    }
}

fn with_extension(file: &Path) -> Option<&'static Format> {
    let extension = file.extension()?.to_str()?;
    FORMATS.iter().find(|f| f.extension.eq_ignore_ascii_case(extension))
}

/// Whether a file has the blocks of a disk of any size.
pub fn has_blocks(file: &Path) -> bool {
    with_extension(file).is_some_and(|f| f.blocks)
}

/// The error for a file that doesn't, for example `.po, .hdv or .2mg file`.
pub fn blocks_required() -> String {
    let extensions: Vec<String> = FORMATS.iter().filter(|f| f.blocks).map(|f| format!(".{}", f.extension)).collect();
    format!("{} file", text::or_list(&extensions))
}

/// Whether a file starts with a 2MG header.
pub fn is_two_mg(file: &Path) -> bool {
    with_extension(file).is_some_and(|f| f.two_mg)
}

/// The extension of a file with a 2MG header.
pub fn two_mg_extension() -> &'static str {
    FORMATS.iter().find(|f| f.two_mg).expect("there is one").extension
}

/// The extension of an image of a disk of this kind.
pub fn extension_of(kind: &str) -> &'static str {
    let format = FORMATS.iter().find(|f| f.layouts.iter().any(|l| l().kind == kind));
    format.expect("there is an image format for it").extension
}

/// The table of extensions at the end of a command's help.
pub fn extensions_help() -> String {
    let width = FORMATS.iter().map(|f| f.extension.len()).max().unwrap_or(0) + 1;
    let lines = FORMATS.iter().map(|f| {
        let kinds: Vec<&str> = f.layouts.iter().map(|l| l().kind).collect();
        format!("\n  {:width$}  {}", format!(".{}", f.extension), drive::for_disks(&kinds, f.blocks))
    });
    format!("File extensions:{}", lines.collect::<String>())
}

/// The formats whose image `format` creates, as their size is that of one disk.
pub fn created_help() -> String {
    let extensions: Vec<String> = FORMATS.iter().filter(|f| f.only_layout().is_some()).map(|f| format!(".{}", f.extension)).collect();
    format!("A {} image file is created if it doesn't exist.", text::or_list(&extensions))
}

/// The format of an image `data` with `format`'s extension. A DSK file can be in the order
/// of a PO.
pub fn of_data(format: &'static Format, data: &[u8]) -> &'static Format {
    let apple = format.in_order() && format.holds(&apple::sixteen()) && data.len() as u64 == apple::sixteen().bytes();
    match apple && is_in_prodos_order(data) {
        true => FORMATS.iter().find(|f| !f.in_order()).expect("PO is one"),
        false => format,
    }
}

/// The format in the order of ProDOS's blocks, and the one in DOS 3.3's.
pub fn apple_order(prodos: bool) -> &'static Format {
    FORMATS.iter().find(|f| f.holds(&apple::sixteen()) && f.in_order() != prodos).expect("there is one of each")
}

/// Each format's extension and name.
#[cfg(test)]
pub fn names() -> impl Iterator<Item = (&'static str, &'static str)> {
    FORMATS.iter().map(|f| (f.extension, f.name))
}

pub fn for_size(bytes: u64) -> Option<&'static Format> {
    FORMATS.iter().find(|f| f.layout(bytes).is_some())
}

pub fn for_layout(layout: &Layout) -> impl Iterator<Item = &'static Format> {
    FORMATS.iter().filter(|f| f.holds(layout))
}

impl Format {
    /// Whether an image of this format can be a disk with `layout`.
    pub fn holds(&self, layout: &Layout) -> bool {
        self.layouts.iter().any(|l| l().kind == layout.kind)
    }

    /// The layout of an image of `bytes` bytes. None when that isn't the size
    /// of an image of this format.
    pub fn layout(&self, bytes: u64) -> Option<Layout> {
        self.all_layouts().into_iter().find(|l| self.size_is(l, bytes))
    }

    pub fn all_layouts(&self) -> Vec<Layout> {
        self.layouts.iter().chain(self.larger).map(|l| l()).collect()
    }

    /// The error for an image whose size isn't one of a disk with one of `layouts`.
    pub fn size_required(&self, layouts: &[Layout]) -> String {
        let sizes = layouts.iter().flat_map(|l| [Some(l.bytes()), self.has_errors().then(|| self.size_with_errors(l))]);
        let sizes: Vec<String> = sizes.flatten().map(|n| n.to_string()).collect();
        format!("size must be {} bytes", text::or_list(&sizes))
    }

    fn size_with_errors(&self, layout: &Layout) -> u64 {
        layout.bytes() + layout.sectors() * self.extra as u64
    }

    /// The error for an image with another extension.
    pub fn extension_required(&self) -> String {
        format!("the extension must be .{}", self.extension)
    }

    /// The layout of the one disk this format is for. None when it is for disks
    /// of more than one size.
    pub fn only_layout(&self) -> Option<Layout> {
        match self.layouts {
            [l] => Some(l()),
            _ => None,
        }
    }

    /// The place in an image of the layout's sector `n`, both counted from 0.
    pub fn place(&self, n: u64) -> u64 {
        match self.order {
            Some(order) => {
                let per_track = order.len() as u64;
                let at = order.iter().position(|&s| s as u64 == n % per_track).expect("every sector has a place");
                n - n % per_track + at as u64
            }
            None => n,
        }
    }

    /// Whether the image's sectors are in the layout's order.
    pub fn in_order(&self) -> bool {
        self.order.is_none()
    }

    /// `data`, the sectors of a disk or of some of its tracks in the layout's order, in the
    /// image's.
    pub fn image_order(&self, data: &[u8], sector_size: usize) -> Vec<u8> {
        self.reorder(data, sector_size, true)
    }

    /// The other way round.
    pub fn layout_order(&self, data: &[u8], sector_size: usize) -> Vec<u8> {
        self.reorder(data, sector_size, false)
    }

    fn reorder(&self, data: &[u8], sector_size: usize, to_image: bool) -> Vec<u8> {
        if self.in_order() {
            return data.to_vec();
        }
        let mut out = vec![0; data.len()];
        let bytes = |n: u64| n as usize * sector_size..(n as usize + 1) * sector_size;
        for n in 0..(data.len() / sector_size) as u64 {
            let (from, to) = if to_image { (n, self.place(n)) } else { (self.place(n), n) };
            out[bytes(to)].copy_from_slice(&data[bytes(from)]);
        }
        out
    }

    /// Whether an image can have an error for each sector.
    pub fn has_errors(&self) -> bool {
        self.extra > 0
    }

    /// Whether an image of a disk with `layout` can be `bytes` bytes.
    pub fn size_is(&self, layout: &Layout, bytes: u64) -> bool {
        bytes == layout.bytes() || (self.has_errors() && bytes == self.size_with_errors(layout))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn name(file: &str) -> Option<&'static str> {
        for_file(Path::new(file)).map(|f| f.name)
    }

    #[test]
    fn the_extension_selects_the_format() {
        assert_eq!(name("wb31.adf"), Some("ADF"));
        assert_eq!(name("dir.d64/WB31.ADF"), Some("ADF"));
        assert_eq!(name("game.D64"), Some("D64"));
        assert_eq!(name("disk.img"), None);
        assert_eq!(name("d64"), None);
    }

    #[test]
    fn a_format_holds_its_own_disks() {
        let (adf, d64) = (for_file(Path::new("a.adf")).unwrap(), for_file(Path::new("a.d64")).unwrap());
        for (layout, format) in [(amiga::dd(), adf), (amiga::hd(), adf), (commodore::d1541(), d64)] {
            assert_eq!(for_layout(&layout).collect::<Vec<_>>(), [format]);
            assert_eq!(format.layout(layout.bytes()), Some(layout));
        }
        assert!(!adf.holds(&commodore::d1541()));
        assert!(!d64.holds(&amiga::dd()));
    }

    #[test]
    fn a_d64_can_have_an_error_for_each_sector() {
        let d64 = for_file(Path::new("a.d64")).unwrap();
        assert_eq!(d64.layout(175_531), Some(commodore::d1541()));
        assert_eq!(d64.layout(196_608), Some(commodore::d1541_40()));
        assert_eq!(d64.layout(197_376), Some(commodore::d1541_40()));
        assert_eq!(d64.only_layout(), Some(commodore::d1541()));
        let adf = for_file(Path::new("a.adf")).unwrap();
        assert_eq!(adf.layout(901_120 + 1760), None);
    }
}

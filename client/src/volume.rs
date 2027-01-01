//! Empty volumes on floppy disks. Each DOS has the ones that it writes.

use std::io;
use std::sync::Arc;

use crate::codes::FORMAT_TRACK;
use crate::disk::Disk;
use crate::files::Session;
use crate::floppy::{Status, check_protected, erased, fail, in_sentence, with_state};
use crate::fs::{self, options::Fs};
use crate::layout::{Layout, Track};
use crate::stop;

/// Options of the volume `format` and `test-floppy` write.
#[derive(Clone, Copy, Default)]
pub struct Options<'a> {
    pub name: Option<&'a str>,
    pub fs: Option<Fs>,
    pub id: Option<&'a str>,
    /// Only the first side of a disk in a drive that uses both.
    pub single_sided: bool,
}

/// An empty volume to write to a floppy disk.
#[derive(Debug)]
pub struct Volume {
    pub name: String,
    empty: Box<dyn Empty>,
}

/// What a DOS writes for an empty volume.
pub trait Empty: std::fmt::Debug {
    /// The ID of a disk that has one.
    fn id(&self) -> Option<Vec<u8>>;

    /// The filesystem as messages display it.
    fn filesystem(&self) -> String;

    /// Formats every track and writes the volume, displaying progress.
    fn format(&self, disk: &Disk, layout: &Layout, dev: &str) -> Result<(), String>;

    /// Writes the volume to a disk whose tracks are already formatted.
    fn write(&self, disk: &Disk, layout: &Layout) -> Result<(), String>;

    /// Formats a disk that a test can't write to without it. Returns the tracks that failed,
    /// counted from 0 in the layout.
    fn before_test(&self, disk: &Disk, layout: &Layout, dev: &str) -> Result<Vec<usize>, NotFormatted>;

    /// Whether the rest of the disk can be tested when the tracks `bad` couldn't be formatted.
    fn can_test(&self, layout: &Layout, bad: &[usize]) -> bool;

    /// Writes the volume to a disk that a test has just overwritten.
    fn write_after_test(&self, disk: &Disk, layout: &Layout) -> Result<(), String>;
}

/// Why `before_test` didn't finish, by how it leaves the disk.
pub enum NotFormatted {
    Unchanged(String),
    Partial(String),
    Stopped(io::Error),
}

impl Volume {
    /// The volume for a disk with `layout`, with the defaults for an option that
    /// wasn't provided. Fails when an option isn't for the disk.
    pub fn new(layout: &Layout, o: Options) -> Result<Self, String> {
        match fs::of(layout) {
            None => Err(format!("format doesn't support {} disks", layout.kind)),
            Some(dos) => dos.new_volume(Some(layout), &o),
        }
    }

    pub fn new_of(name: String, empty: impl Empty + 'static) -> Self {
        Self { name, empty: Box::new(empty) }
    }

    pub fn id(&self) -> Option<Vec<u8>> {
        self.empty.id()
    }

    pub fn filesystem(&self) -> String {
        self.empty.filesystem()
    }

    pub fn format(&self, disk: &Disk, layout: &Layout, dev: &str) -> Result<(), String> {
        check_protected(disk)?;
        self.empty.format(disk, layout, dev).map_err(|why| match why.as_str() {
            STOPPED => format!("Format aborted. {}", erased(disk, dev)),
            _ => with_state(why, format!("Format failed. {}", erased(disk, dev))),
        })
    }

    pub fn write(&self, disk: &Disk, layout: &Layout) -> Result<(), String> {
        self.empty.write(disk, layout)
    }

    pub fn before_test(&self, disk: &Disk, layout: &Layout, dev: &str) -> Result<Vec<usize>, NotFormatted> {
        self.empty.before_test(disk, layout, dev)
    }

    pub fn can_test(&self, layout: &Layout, bad: &[usize]) -> bool {
        self.empty.can_test(layout, bad)
    }

    pub fn write_after_test(&self, disk: &Disk, layout: &Layout) -> Result<(), String> {
        self.empty.write_after_test(disk, layout)
    }
}

/// The name of the volume on a floppy disk, if it has one that can be read.
pub fn name(disk: &Arc<Disk>) -> Option<String> {
    let own = disk.layout().and_then(|l| fs::of(&l)?.medium()?.volume_name(disk, &l));
    own.unwrap_or_else(|| Session::open(disk.clone()).ok().and_then(|mut s| s.first_volume_name()))
}

/// Displays that a disk is about to be formatted as part of another command.
pub fn show_formatting(disk: &Disk, dev: &str) {
    println!("Formatting {}...", in_sentence(disk, dev));
}

pub fn write_sectors(disk: &Disk, sectors: Vec<(u64, Vec<u8>)>) -> Result<(), String> {
    sectors.iter().try_for_each(|(n, data)| disk.raw(|b| b.write(*n, data)).map_err(|e| fail(disk, &e)))
}

/// Formats every track of a disk, then writes the tracks with the
/// volume's blocks. An image file has no tracks to format, so all of it is
/// written.
pub fn format_controlled(disk: &Disk, layout: &Layout, volume: &[u8], id: [u8; 2]) -> Result<(), String> {
    let mut status = Status::new();
    let r = if disk.supports(FORMAT_TRACK) {
        let tracks = layout.tracks();
        let total = tracks.len() + used_tracks(layout, volume).count();
        tracks
            .iter()
            .enumerate()
            .try_for_each(|(n, track)| {
                stopped()?;
                status.show(format!("Writing: {}%", n * 100 / total));
                disk.raw(|b| b.format_track(track, id)).map_err(|e| fail(disk, &e))
            })
            .and_then(|()| {
                write_used_tracks(disk, layout, volume, |n, _| {
                    stopped()?;
                    status.show(format!("Writing: {}%", (tracks.len() + n) * 100 / total));
                    Ok(())
                })
            })
    } else {
        let tracks = layout.tracks();
        tracks.iter().enumerate().try_for_each(|(n, track)| {
            stopped()?;
            status.show(format!("Writing: {}%", n * 100 / tracks.len()));
            write_whole(disk, track, volume)
        })
    };
    if r.is_ok() {
        status.show("Writing: 100%".to_string());
    }
    status.end();
    r
}

/// The error of a format that Ctrl-C stopped.
pub const STOPPED: &str = "stopped";

/// Fails with STOPPED once Ctrl-C has been pressed.
fn stopped() -> Result<(), String> {
    stop::check().map_err(|_| STOPPED.to_string())
}

fn write_whole(disk: &Disk, track: &Track, volume: &[u8]) -> Result<(), String> {
    let at = track.offset as usize;
    disk.raw(|b| b.write(track.first, &volume[at..at + track.bytes()])).map_err(|e| fail(disk, &e))
}

/// The tracks with a volume's blocks. The DOS doesn't read the free blocks on
/// the other tracks.
fn used_tracks<'a>(layout: &'a Layout, volume: &'a [u8]) -> impl Iterator<Item = &'a Track> {
    layout.tracks().iter().filter(|t| {
        let at = t.offset as usize;
        volume[at..at + t.bytes()].iter().any(|&b| b != 0)
    })
}

/// Writes the tracks with the volume's blocks. `before` is called with the
/// count written and the total before each.
pub fn write_used_tracks(
    disk: &Disk,
    layout: &Layout,
    volume: &[u8],
    mut before: impl FnMut(usize, usize) -> Result<(), String>,
) -> Result<(), String> {
    let tracks: Vec<_> = used_tracks(layout, volume).collect();
    for (n, track) in tracks.iter().enumerate() {
        before(n, tracks.len())?;
        write_whole(disk, track, volume)?;
    }
    Ok(())
}

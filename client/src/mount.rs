//! The messages of a mount, the same on every system.

use std::io;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex};

use crate::disk::Disk;
use crate::text;

/// The mount of one drive as its user sees it.
pub struct Report {
    /// The drive's name, for example `HD0`.
    name: String,
    dir: PathBuf,
    file: &'static str,
    disk: Arc<Disk>,
    /// The failure displayed last, with no success since.
    last: Mutex<Option<String>>,
}

impl Report {
    pub fn new(disk: Arc<Disk>, dir: &Path, file: &'static str) -> Self {
        Self {
            name: disk.source().to_string(),
            dir: dir.to_path_buf(),
            file,
            disk,
            last: Mutex::new(None),
        }
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn file(&self) -> &'static str {
        self.file
    }

    /// The mount failed. `error` is the system's message.
    pub fn cannot_mount(&self, error: &str) -> String {
        format!("{}: cannot mount\n{}.", self.name, error.trim_end_matches('.'))
    }

    /// The unmount failed. `error` is the system's message.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    pub fn cannot_unmount(&self, error: &str) -> String {
        format!("{}: cannot unmount\n{}.", self.name, error.trim_end_matches('.'))
    }

    pub fn mounted(&self) {
        // A bare drive letter requires its backslash before a file name is
        // joined.
        let dir = match self.dir.components().next_back() {
            Some(Component::Prefix(_)) => self.dir.join(Component::RootDir.as_os_str()),
            _ => self.dir.to_path_buf(),
        };
        println!("{}: mounted as {}", self.name, dir.join(self.file).display());
        println!("Press Ctrl-C to unmount.");
    }

    /// Why the mount is ending, when the drive can no longer be used.
    pub fn ended(&self, reason: &str) {
        eprintln!("{reason}");
    }

    /// A program is using the mount. `ended` is whether the mount is ending
    /// because the drive can no longer be used, which keeps trying.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    pub fn busy(&self, ended: bool) {
        println!("{}: cannot unmount", self.name);
        println!("A program is using {}.", self.dir.display());
        if ended {
            println!("Close the program to unmount {}.", self.name);
        } else {
            println!("Close the program and press Ctrl-C again.");
        }
    }

    pub fn unmounted(&self) {
        println!("{}: unmounted", self.name);
    }

    /// A request to the drive failed. The same failure isn't displayed twice
    /// in a row, and the end of the mount is displayed by `ended`.
    pub fn failed(&self, e: &io::Error) {
        if self.disk.has_ended() {
            return;
        }
        let message = text::os(e);
        let mut last = self.last.lock().unwrap();
        if last.as_deref() != Some(&message) {
            eprintln!("{message}");
            *last = Some(message);
        }
    }

    /// A request to the drive succeeded.
    pub fn succeeded(&self) {
        *self.last.lock().unwrap() = None;
    }
}

/// Whether `mounts`, the contents of /proc/self/mounts, has or-dm's mount on `dir`.
#[cfg(any(target_os = "linux", all(test, unix)))]
pub fn is_mounted(mounts: &[u8], dir: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;

    mounts.split(|&b| b == b'\n').any(|line| {
        let mut fields = line.split(|&b| b == b' ');
        let (source, on, kind) = (fields.next(), fields.next(), fields.next());
        source == Some(SOURCE.as_bytes())
            && kind.is_some_and(|k| k.starts_with(b"fuse"))
            && on.is_some_and(|on| unescape(on) == dir.as_os_str().as_bytes())
    })
}

/// The mount's source in the list of mounts.
#[cfg(any(target_os = "linux", all(test, unix)))]
pub const SOURCE: &str = "or-dm";

/// A path in /proc/self/mounts, where a space, tab, line feed and backslash are each
/// a backslash and three octal digits.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn unescape(path: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(path.len());
    let mut at = 0;
    while at < path.len() {
        match path[at..] {
            [b'\\', a @ b'0'..=b'3', b @ b'0'..=b'7', c @ b'0'..=b'7', ..] => {
                out.push((a - b'0') << 6 | (b - b'0') << 3 | (c - b'0'));
                at += 4;
            }
            _ => {
                out.push(path[at]);
                at += 1;
            }
        }
    }
    out
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    /// Lines as Linux writes them.
    #[test]
    fn a_mount_is_found_by_its_directory() {
        let mounts = b"/dev/sda1 / ext4 rw,relatime 0 0\n\
            or-dm /mnt/my\\040disk\\134x fuse rw,nosuid,nodev,relatime,user_id=1000,group_id=1000 0 0\n\
            sshfs /mnt/other fuse.sshfs rw 0 0\n";
        assert!(is_mounted(mounts, Path::new("/mnt/my disk\\x")));
        assert!(!is_mounted(mounts, Path::new("/mnt/my")));
        assert!(!is_mounted(mounts, Path::new("/mnt/other")));
        assert!(!is_mounted(b"", Path::new("/mnt/other")));
    }
}

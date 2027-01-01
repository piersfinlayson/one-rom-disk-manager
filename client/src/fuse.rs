//! FUSE mount of a directory containing only the disk file.

use std::ffi::{CString, OsStr};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::{Command, Output};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime};

use fuser::{
    BsdFileFlags, Config, Errno, FileAttr, FileHandle, FileType, Filesystem, FopenFlags,
    Generation, INodeNo, LockOwner, MountOption, OpenFlags, ReplyAttr, ReplyData, ReplyDirectory,
    ReplyEmpty, ReplyEntry, ReplyOpen, ReplyWrite, Request, TimeOrNow, WriteFlags,
};

use crate::disk::Disk;
use crate::mount::{Report, SOURCE, is_mounted};
use crate::{stop, text};

const FILE: INodeNo = INodeNo(2);
const TTL: Duration = Duration::from_secs(1);

struct DiskFs {
    disk: Arc<Disk>,
    report: Arc<Report>,
    /// A write-protected floppy disk.
    read_only: bool,
    uid: u32,
    gid: u32,
    created: SystemTime,
    mtime: Mutex<SystemTime>,
}

impl DiskFs {
    fn attr(&self, ino: INodeNo) -> Option<FileAttr> {
        let (kind, perm, size, nlink) = match ino {
            INodeNo::ROOT => (FileType::Directory, 0o755, 0, 2),
            FILE => (FileType::RegularFile, if self.read_only { 0o444 } else { 0o644 }, self.disk.size(), 1),
            _ => return None,
        };
        let mtime = *self.mtime.lock().unwrap();
        Some(FileAttr {
            ino,
            size,
            blocks: size.div_ceil(512),
            atime: mtime,
            mtime,
            ctime: mtime,
            crtime: self.created,
            kind,
            perm,
            nlink,
            uid: self.uid,
            gid: self.gid,
            rdev: 0,
            blksize: 512,
            flags: 0,
        })
    }
}

impl Filesystem for DiskFs {
    fn lookup(&self, _req: &Request, parent: INodeNo, name: &OsStr, reply: ReplyEntry) {
        match (parent, self.attr(FILE)) {
            (INodeNo::ROOT, Some(attr)) if name == self.report.file() => {
                reply.entry(&TTL, &attr, Generation(0))
            }
            _ => reply.error(Errno::ENOENT),
        }
    }

    fn getattr(&self, _req: &Request, ino: INodeNo, _fh: Option<FileHandle>, reply: ReplyAttr) {
        match self.attr(ino) {
            Some(attr) => reply.attr(&TTL, &attr),
            None => reply.error(Errno::ENOENT),
        }
    }

    fn setattr(
        &self,
        _req: &Request,
        ino: INodeNo,
        mode: Option<u32>,
        uid: Option<u32>,
        gid: Option<u32>,
        size: Option<u64>,
        _atime: Option<TimeOrNow>,
        mtime: Option<TimeOrNow>,
        _ctime: Option<SystemTime>,
        _fh: Option<FileHandle>,
        _crtime: Option<SystemTime>,
        _chgtime: Option<SystemTime>,
        _bkuptime: Option<SystemTime>,
        _flags: Option<BsdFileFlags>,
        _kill_suid_gid: bool,
        reply: ReplyAttr,
    ) {
        if self.attr(ino).is_none() {
            return reply.error(Errno::ENOENT);
        }
        if size.is_some_and(|s| ino != FILE || s != self.disk.size()) {
            return reply.error(Errno::EINVAL);
        }
        if mode.is_some() || uid.is_some() || gid.is_some() {
            return reply.error(Errno::EPERM);
        }
        match mtime {
            Some(TimeOrNow::SpecificTime(t)) => *self.mtime.lock().unwrap() = t,
            Some(TimeOrNow::Now) => *self.mtime.lock().unwrap() = SystemTime::now(),
            None => {}
        }
        reply.attr(&TTL, &self.attr(ino).unwrap())
    }

    fn open(
        &self,
        _req: &Request,
        ino: INodeNo,
        _flags: OpenFlags,
        _kill_suid_gid: bool,
        reply: ReplyOpen,
    ) {
        match ino {
            FILE => reply.opened(FileHandle(0), FopenFlags::empty()),
            INodeNo::ROOT => reply.error(Errno::EISDIR),
            _ => reply.error(Errno::ENOENT),
        }
    }

    fn read(
        &self,
        _req: &Request,
        ino: INodeNo,
        _fh: FileHandle,
        offset: u64,
        size: u32,
        _flags: OpenFlags,
        _lock_owner: Option<LockOwner>,
        reply: ReplyData,
    ) {
        if ino != FILE {
            return reply.error(Errno::EISDIR);
        }
        match self.disk.read(offset, size as usize) {
            Ok(data) => {
                self.report.succeeded();
                reply.data(&data)
            }
            Err(e) => reply.error(errno(&self.report, e)),
        }
    }

    fn write(
        &self,
        _req: &Request,
        ino: INodeNo,
        _fh: FileHandle,
        offset: u64,
        data: &[u8],
        _write_flags: WriteFlags,
        _flags: OpenFlags,
        _lock_owner: Option<LockOwner>,
        reply: ReplyWrite,
    ) {
        if ino != FILE {
            return reply.error(Errno::EISDIR);
        }
        if self.read_only {
            return reply.error(Errno::EROFS);
        }
        match self.disk.write(offset, data) {
            Ok(()) => {
                self.report.succeeded();
                *self.mtime.lock().unwrap() = SystemTime::now();
                reply.written(data.len() as u32)
            }
            Err(e) => reply.error(errno(&self.report, e)),
        }
    }

    // Every write reached the backend before it was acknowledged.
    fn flush(
        &self,
        _req: &Request,
        _ino: INodeNo,
        _fh: FileHandle,
        _lock_owner: LockOwner,
        reply: ReplyEmpty,
    ) {
        reply.ok()
    }

    fn fsync(
        &self,
        _req: &Request,
        _ino: INodeNo,
        _fh: FileHandle,
        _datasync: bool,
        reply: ReplyEmpty,
    ) {
        reply.ok()
    }

    fn readdir(
        &self,
        _req: &Request,
        ino: INodeNo,
        _fh: FileHandle,
        offset: u64,
        mut reply: ReplyDirectory,
    ) {
        if ino != INodeNo::ROOT {
            return reply.error(Errno::ENOTDIR);
        }
        let entries = [
            (INodeNo::ROOT, FileType::Directory, "."),
            (INodeNo::ROOT, FileType::Directory, ".."),
            (FILE, FileType::RegularFile, self.report.file()),
        ];
        for (i, (ino, kind, name)) in entries.iter().enumerate().skip(offset as usize) {
            if reply.add(*ino, i as u64 + 1, *kind, name) {
                break;
            }
        }
        reply.ok()
    }
}

fn errno(report: &Report, e: io::Error) -> Errno {
    report.failed(&e);
    match e.kind() {
        io::ErrorKind::FileTooLarge => Errno::EFBIG,
        _ => Errno::EIO,
    }
}

/// Mounts the disk's file in the directory and serves it until Ctrl-C or the
/// end of the session. The error is the text to display.
pub fn mount(disk: Arc<Disk>, read_only: bool, report: Arc<Report>) -> Result<(), String> {
    let now = SystemTime::now();
    let fs = DiskFs {
        disk: disk.clone(),
        report: report.clone(),
        read_only,
        uid: unsafe { libc::getuid() },
        gid: unsafe { libc::getgid() },
        created: now,
        mtime: Mutex::new(now),
    };
    // FUSE doesn't time requests out, so a slow request waits.
    let mut config = Config::default();
    config.mount_options = vec![
        MountOption::FSName(SOURCE.into()),
        MountOption::DefaultPermissions,
    ];
    if read_only {
        config.mount_options.push(MountOption::RO);
    }
    // Resolved before the mount, because it is then or-dm that answers for it.
    let dir = report.dir().canonicalize().map_err(|e| report.cannot_mount(&text::os(&e)))?;
    let session = fuser::spawn_mount(fs, &dir, &config)
        .map_err(|e| report.cannot_mount(&text::os(&e)))?;
    report.mounted();
    let mut has_ended = false;
    loop {
        while !stop::requested() && !disk.has_ended() {
            thread::sleep(Duration::from_millis(100));
        }
        stop::clear();
        let just_ended = !has_ended && disk.has_ended();
        if just_ended {
            report.ended(&disk.wait_ended());
            has_ended = true;
        }
        if unmount(&dir).map_err(|e| report.cannot_unmount(&e))? {
            break;
        }
        if !has_ended {
            report.busy(false);
            continue;
        }
        if just_ended {
            report.busy(true);
        }
        thread::sleep(Duration::from_secs(1));
    }
    drop(session);
    report.unmounted();
    Ok(())
}

/// Unmounts `dir`. False if a program is using it, and it is then still mounted.
/// fuser's own unmount removes the mount at once and leaves the program with the file
/// open, which or-dm would have to go on serving.
fn unmount(dir: &Path) -> Result<bool, String> {
    let mounts = std::fs::read("/proc/self/mounts").map_err(|e| text::os(&e))?;
    if !is_mounted(&mounts, dir) {
        return Ok(true);
    }
    let on = CString::new(dir.as_os_str().as_bytes()).map_err(|e| e.to_string())?;
    if unsafe { libc::umount2(on.as_ptr(), 0) } == 0 {
        return Ok(true);
    }
    let e = io::Error::last_os_error();
    match e.raw_os_error() {
        Some(libc::EBUSY) => return Ok(false),
        // Only root can unmount without fusermount.
        Some(libc::EPERM) => {}
        _ => return Err(text::os(&e)),
    }
    let r = fusermount(dir).map_err(|e| format!("fusermount3: {}", text::os(&e)))?;
    let error = String::from_utf8_lossy(&r.stderr).trim().to_string();
    match r.status.success() {
        true => Ok(true),
        // Its status is the same for every failure.
        false if error.ends_with("busy") => Ok(false),
        false => Err(error),
    }
}

/// Runs fusermount3, or fusermount where there is only FUSE 2.
fn fusermount(dir: &Path) -> io::Result<Output> {
    let run = |program: &OsStr| Command::new(program).env("LC_ALL", "C").args(["-u", "--"]).arg(dir).output();
    // fuser uses this for the mount too.
    if let Some(program) = std::env::var_os("FUSERMOUNT_PATH") {
        return run(&program);
    }
    match run(OsStr::new("fusermount3")) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => run(OsStr::new("fusermount")),
        r => r,
    }
}

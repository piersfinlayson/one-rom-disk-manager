//! NFSv3 export of a directory containing only the disk file, mounted with
//! the macOS NFS client.

use std::ffi::{CStr, CString};
use std::io;
use std::net::{Ipv4Addr, SocketAddr};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use bytes::Bytes;
use nfs3_server::nfs3_types::nfs3::{
    Nfs3Option, createverf3, fattr3, filename3, ftype3, nfspath3, nfsstat3, nfstime3, sattr3,
    set_mtime, specdata3, stable_how,
};
use nfs3_server::tcp::{Builder, NFSTcp};
use nfs3_server::vfs::{
    DirEntryPlus, FileHandleU64, NextResult, NfsFileSystem, NfsReadFileSystem, ReadDirPlusIterator,
};
use tokio::signal::unix::{SignalKind, signal};

use crate::disk::Disk;
use crate::mount::Report;
use crate::{stop, text};

const ROOT: u64 = 1;
const FILE: u64 = 2;

struct DiskFs {
    disk: Arc<Disk>,
    report: Arc<Report>,
    /// A write-protected floppy disk.
    read_only: bool,
    uid: u32,
    gid: u32,
    created: nfstime3,
    mtime: Mutex<nfstime3>,
}

fn now() -> nfstime3 {
    SystemTime::now().try_into().unwrap_or_default()
}

fn status(report: &Report, e: io::Error) -> nfsstat3 {
    report.failed(&e);
    match e.kind() {
        io::ErrorKind::FileTooLarge => nfsstat3::NFS3ERR_FBIG,
        _ => nfsstat3::NFS3ERR_IO,
    }
}

impl DiskFs {
    fn attr(&self, id: u64) -> Result<fattr3, nfsstat3> {
        let (type_, mode, size) = match id {
            ROOT => (ftype3::NF3DIR, 0o755, 0),
            FILE => (ftype3::NF3REG, if self.read_only { 0o444 } else { 0o644 }, self.disk.size()),
            _ => return Err(nfsstat3::NFS3ERR_STALE),
        };
        let mtime = *self.mtime.lock().unwrap();
        Ok(fattr3 {
            type_,
            mode,
            nlink: if id == ROOT { 2 } else { 1 },
            uid: self.uid,
            gid: self.gid,
            size,
            used: size,
            rdev: specdata3::default(),
            fsid: 0,
            fileid: id,
            atime: mtime,
            mtime,
            ctime: if id == ROOT { self.created } else { mtime },
        })
    }

    fn file(id: &FileHandleU64) -> Result<(), nfsstat3> {
        match id.as_u64() {
            FILE => Ok(()),
            ROOT => Err(nfsstat3::NFS3ERR_ISDIR),
            _ => Err(nfsstat3::NFS3ERR_STALE),
        }
    }
}

struct DirIter(Option<DirEntryPlus<FileHandleU64>>);

impl ReadDirPlusIterator<FileHandleU64> for DirIter {
    async fn next(&mut self) -> NextResult<DirEntryPlus<FileHandleU64>> {
        match self.0.take() {
            Some(e) => NextResult::Ok(e),
            None => NextResult::Eof,
        }
    }
}

impl NfsReadFileSystem for DiskFs {
    type Handle = FileHandleU64;

    fn root_dir(&self) -> FileHandleU64 {
        ROOT.into()
    }

    async fn lookup(
        &self,
        dir: &FileHandleU64,
        name: &filename3<'_>,
    ) -> Result<FileHandleU64, nfsstat3> {
        if dir.as_u64() != ROOT {
            return Err(nfsstat3::NFS3ERR_NOTDIR);
        }
        match name.as_ref() {
            b"." | b".." => Ok(ROOT.into()),
            n if n == self.report.file().as_bytes() => Ok(FILE.into()),
            _ => Err(nfsstat3::NFS3ERR_NOENT),
        }
    }

    async fn getattr(&self, id: &FileHandleU64) -> Result<fattr3, nfsstat3> {
        self.attr(id.as_u64())
    }

    async fn read(
        &self,
        id: &FileHandleU64,
        offset: u64,
        count: u32,
    ) -> Result<(Bytes, bool), nfsstat3> {
        Self::file(id)?;
        let disk = self.disk.clone();
        let data = tokio::task::spawn_blocking(move || disk.read(offset, count as usize))
            .await
            .map_err(|_| nfsstat3::NFS3ERR_IO)?
            .map_err(|e| status(&self.report, e))?;
        self.report.succeeded();
        let eof = offset + data.len() as u64 >= self.disk.size();
        Ok((data.into(), eof))
    }

    async fn readdirplus(
        &self,
        dir: &FileHandleU64,
        cookie: u64,
    ) -> Result<impl ReadDirPlusIterator<FileHandleU64>, nfsstat3> {
        if dir.as_u64() != ROOT {
            return Err(nfsstat3::NFS3ERR_NOTDIR);
        }
        let entry = match cookie {
            0 => Some(DirEntryPlus {
                fileid: FILE,
                name: self.report.file().as_bytes().to_vec().into(),
                cookie: FILE,
                name_attributes: self.attr(FILE).ok(),
                name_handle: Some(FILE.into()),
            }),
            FILE => None,
            _ => return Err(nfsstat3::NFS3ERR_BAD_COOKIE),
        };
        Ok(DirIter(entry))
    }

    async fn readlink(&self, _id: &FileHandleU64) -> Result<nfspath3<'_>, nfsstat3> {
        Err(nfsstat3::NFS3ERR_INVAL)
    }
}

impl NfsFileSystem for DiskFs {
    async fn setattr(&self, id: &FileHandleU64, attr: sattr3) -> Result<fattr3, nfsstat3> {
        let id = id.as_u64();
        self.attr(id)?;
        if let Nfs3Option::Some(size) = attr.size
            && (id != FILE || size != self.disk.size())
        {
            return Err(nfsstat3::NFS3ERR_INVAL);
        }
        if matches!(attr.mode, Nfs3Option::Some(_))
            || matches!(attr.uid, Nfs3Option::Some(_))
            || matches!(attr.gid, Nfs3Option::Some(_))
        {
            return Err(nfsstat3::NFS3ERR_PERM);
        }
        match attr.mtime {
            set_mtime::SET_TO_CLIENT_TIME(t) => *self.mtime.lock().unwrap() = t,
            set_mtime::SET_TO_SERVER_TIME => *self.mtime.lock().unwrap() = now(),
            set_mtime::DONT_CHANGE => {}
        }
        self.attr(id)
    }

    async fn write(
        &self,
        id: &FileHandleU64,
        offset: u64,
        data: Bytes,
        _stable: stable_how,
    ) -> Result<(fattr3, stable_how), nfsstat3> {
        Self::file(id)?;
        if self.read_only {
            return Err(nfsstat3::NFS3ERR_ROFS);
        }
        let disk = self.disk.clone();
        tokio::task::spawn_blocking(move || disk.write(offset, &data))
            .await
            .map_err(|_| nfsstat3::NFS3ERR_IO)?
            .map_err(|e| status(&self.report, e))?;
        self.report.succeeded();
        *self.mtime.lock().unwrap() = now();
        // The backend has written the data, whatever stability the client
        // requested.
        Ok((self.attr(FILE)?, stable_how::FILE_SYNC))
    }

    async fn create(
        &self,
        _dir: &FileHandleU64,
        _name: &filename3<'_>,
        _attr: sattr3,
    ) -> Result<(FileHandleU64, fattr3), nfsstat3> {
        Err(nfsstat3::NFS3ERR_ACCES)
    }

    async fn create_exclusive(
        &self,
        _dir: &FileHandleU64,
        _name: &filename3<'_>,
        _verf: createverf3,
    ) -> Result<FileHandleU64, nfsstat3> {
        Err(nfsstat3::NFS3ERR_ACCES)
    }

    async fn mkdir(
        &self,
        _dir: &FileHandleU64,
        _name: &filename3<'_>,
        _attr: sattr3,
    ) -> Result<(FileHandleU64, fattr3), nfsstat3> {
        Err(nfsstat3::NFS3ERR_ACCES)
    }

    async fn remove(&self, _dir: &FileHandleU64, _name: &filename3<'_>) -> Result<(), nfsstat3> {
        Err(nfsstat3::NFS3ERR_ACCES)
    }

    async fn rename<'a>(
        &self,
        _from_dir: &FileHandleU64,
        _from_name: &filename3<'a>,
        _to_dir: &FileHandleU64,
        _to_name: &filename3<'a>,
    ) -> Result<(), nfsstat3> {
        Err(nfsstat3::NFS3ERR_ACCES)
    }

    async fn symlink<'a>(
        &self,
        _dir: &FileHandleU64,
        _name: &filename3<'a>,
        _target: &nfspath3<'a>,
        _attr: &sattr3,
    ) -> Result<(FileHandleU64, fattr3), nfsstat3> {
        Err(nfsstat3::NFS3ERR_ACCES)
    }

    async fn commit(&self, id: &FileHandleU64, _offset: u64, _count: u32) -> Result<(), nfsstat3> {
        // Every write reached the backend before it was acknowledged.
        Self::file(id)
    }
}

/// Options for mount_nfs. They suit the Amiga's speed of about 12 KB a second.
///
/// - `hard`: a slow request waits instead of failing. Once the session has
///   ended the server returns an error.
/// - `timeo=600`: retransmit after 60 s, not 1 s. A request can take about 13 s.
/// - `rsize`, `wsize` and `dsize` of 8192: a request takes about 0.7 s, not
///   2.6 s at the default 32 KB. The client queues up to 16 writes, so the last
///   waits about 13 s.
/// - `readahead=2`: 2 requests are queued ahead of a sequential read, not 16,
///   which would be about 11 s of reading.
const MOUNT_OPTIONS: &str =
    "vers=3,tcp,nolocks,hard,intr,timeo=600,rsize=8192,wsize=8192,dsize=8192,readahead=2";

enum Event {
    Stop,
    Ended(String),
    Retry,
}

/// Mounts the disk's file in `dir` through an NFS server on 127.0.0.1 and
/// serves it until Ctrl-C or the end of the session. The error is the text to
/// display.
pub fn mount(disk: Arc<Disk>, read_only: bool, port: u16, report: Arc<Report>) -> Result<(), String> {
    let dir = report.dir().to_path_buf();
    let fs = DiskFs {
        disk: disk.clone(),
        report: report.clone(),
        read_only,
        uid: unsafe { libc::getuid() },
        gid: unsafe { libc::getgid() },
        created: now(),
        mtime: Mutex::new(now()),
    };
    // The port is in the export name so a mount of this server can be told
    // apart from a mount of another one.
    let export = format!("amiga-{port}");
    let runtime = tokio::runtime::Runtime::new().map_err(|e| report.cannot_mount(&text::os(&e)))?;
    let result = runtime.block_on(async {
        let cannot_mount = |e: io::Error| report.cannot_mount(&text::os(&e));
        let listener = Builder::new()
            .filesystem(fs)
            .export_name(&export)
            .bind(SocketAddr::from((Ipv4Addr::LOCALHOST, port)))
            .await
            .map_err(cannot_mount)?;
        let mut server = tokio::spawn(async move { listener.handle_forever().await });
        let mut term = signal(SignalKind::terminate()).map_err(cannot_mount)?;
        let mut options = format!("{MOUNT_OPTIONS},port={port},mountport={port}");
        if read_only {
            options.push_str(",ro");
        }
        let source = format!("localhost:/{export}");
        let target = dir.clone();
        let status = tokio::task::spawn_blocking(move || {
            Command::new("/sbin/mount_nfs")
                .args(["-o", &options, &source])
                .arg(&target)
                .status()
        })
        .await
        .map_err(|e| cannot_mount(io::Error::other(e)))?
        .map_err(cannot_mount)?;
        if !status.success() {
            let why = match status.code() {
                Some(code) => format!("mount_nfs exited with status {code}"),
                None => "mount_nfs was ended by a signal".to_string(),
            };
            return Err(report.cannot_mount(&why));
        }
        report.mounted();
        let ended_disk = disk.clone();
        let mut ended = tokio::task::spawn_blocking(move || ended_disk.wait_ended());
        let mut has_ended = false;
        let mut told = false;
        let mut retry = tokio::time::interval(Duration::from_secs(1));
        let mut poll = tokio::time::interval(Duration::from_millis(100));
        loop {
            let event = tokio::select! {
                r = &mut server => {
                    return match r.map_err(io::Error::other).and_then(|r| r) {
                        Ok(()) => Ok(()),
                        Err(e) => Err(text::os(&e)),
                    };
                }
                _ = poll.tick() => {
                    if !stop::requested() {
                        continue;
                    }
                    stop::clear();
                    Event::Stop
                }
                _ = term.recv() => Event::Stop,
                r = &mut ended, if !has_ended => Event::Ended(r.map_err(|e| cannot_mount(io::Error::other(e)))?),
                _ = retry.tick(), if has_ended => Event::Retry,
            };
            if let Event::Ended(reason) = &event {
                report.ended(reason);
                has_ended = true;
            }
            // Unmount while the server is still running. A mount left behind
            // by a stopped server hangs or fails the processes that use it.
            let export = export.clone();
            let busy = tokio::task::spawn_blocking(move || unmount_all(&export))
                .await
                .map_err(|e| cannot_mount(io::Error::other(e)))?;
            if busy.is_empty() {
                report.unmounted();
                return Ok(());
            }
            // Only a program using the mount is waited for.
            if let Some((_, e)) = busy.iter().find(|(_, e)| e.raw_os_error() != Some(libc::EBUSY)) {
                return Err(report.cannot_unmount(&text::os(e)));
            }
            if has_ended {
                if !told {
                    report.busy(true);
                    told = true;
                }
            } else {
                report.busy(false);
            }
        }
    });
    // Calls blocked in the backend don't hold up the exit.
    runtime.shutdown_background();
    result
}

/// Unmounts every mount of `export` from this machine. Returns the mount
/// points that failed to unmount.
fn unmount_all(export: &str) -> Vec<(String, io::Error)> {
    let mut failed = Vec::new();
    for (from, on) in nfs_mounts() {
        let ours = from.split_once(":/").is_some_and(|(host, path)| {
            matches!(host, "localhost" | "127.0.0.1") && path == export
        });
        if !ours {
            continue;
        }
        let on_c = CString::new(on.as_str()).unwrap();
        if unsafe { libc::unmount(on_c.as_ptr(), 0) } != 0 {
            failed.push((on, io::Error::last_os_error()));
        }
    }
    failed
}

/// The source and mount point of every NFS mount.
fn nfs_mounts() -> Vec<(String, String)> {
    let mut buf: *mut libc::statfs = std::ptr::null_mut();
    // MNT_NOWAIT reads the kernel's list without querying each file system,
    // which can block on a server that doesn't respond.
    let n = unsafe { libc::getmntinfo(&mut buf, libc::MNT_NOWAIT) };
    if n <= 0 {
        return Vec::new();
    }
    let mounts = unsafe { std::slice::from_raw_parts(buf, n as usize) };
    let text = |s: &[libc::c_char]| {
        unsafe { CStr::from_ptr(s.as_ptr()) }
            .to_string_lossy()
            .into_owned()
    };
    mounts
        .iter()
        .filter(|m| text(&m.f_fstypename) == "nfs")
        .map(|m| (text(&m.f_mntfromname), text(&m.f_mntonname)))
        .collect()
}

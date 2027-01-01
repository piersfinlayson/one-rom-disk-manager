//! WinFsp mount of a drive or directory containing only the disk file.

use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use windows_sys::Win32::Storage::FileSystem::GetLogicalDrives;
use winfsp_wrs::{
    CreateFileInfo, ERROR_FILE_NOT_FOUND, CreateOptions, DirInfo, FileAccessRights, FileAttributes, FileInfo, FileSystem,
    FileSystemInterface, NTSTATUS, PSecurityDescriptor, Params, STATUS_ACCESS_DENIED, STATUS_DISK_FULL,
    STATUS_END_OF_FILE, STATUS_FILE_IS_A_DIRECTORY, STATUS_INVALID_PARAMETER,
    STATUS_IO_DEVICE_ERROR, STATUS_OBJECT_NAME_NOT_FOUND, SecurityDescriptor, U16CStr, U16CString,
    U16String, VolumeInfo, WriteMode, filetime_now, u16cstr,
};

use crate::disk::Disk;
use crate::mount::Report;
use crate::{stop, text};

const ROOT: usize = 1;
const FILE: usize = 2;

struct DiskFs {
    disk: Arc<Disk>,
    report: Arc<Report>,
    /// A write-protected floppy disk.
    read_only: bool,
    security: SecurityDescriptor,
    created: u64,
    mtime: Mutex<u64>,
}

impl DiskFs {
    fn node(&self, name: &U16CStr) -> Result<usize, NTSTATUS> {
        let name = name.to_string_lossy();
        if name == "\\" {
            Ok(ROOT)
        } else if name.strip_prefix('\\') == Some(self.report.file()) {
            Ok(FILE)
        } else {
            Err(STATUS_OBJECT_NAME_NOT_FOUND)
        }
    }

    fn info(&self, node: usize) -> FileInfo {
        let mtime = *self.mtime.lock().unwrap();
        let mut info = FileInfo::default();
        info.set_creation_time(self.created)
            .set_last_access_time(mtime)
            .set_last_write_time(mtime)
            .set_change_time(mtime)
            .set_index_number(node as u64);
        if node == ROOT {
            info.set_file_attributes(FileAttributes::DIRECTORY);
        } else {
            let size = self.disk.size();
            let attributes = if self.read_only { FileAttributes::READONLY } else { FileAttributes::NORMAL };
            info.set_file_attributes(attributes)
                .set_file_size(size)
                .set_allocation_size(size);
        }
        info
    }
}

fn status(report: &Report, e: io::Error) -> NTSTATUS {
    report.failed(&e);
    match e.kind() {
        io::ErrorKind::FileTooLarge => STATUS_DISK_FULL,
        _ => STATUS_IO_DEVICE_ERROR,
    }
}

impl FileSystemInterface for DiskFs {
    type FileContext = usize;

    const GET_VOLUME_INFO_DEFINED: bool = true;
    const GET_SECURITY_BY_NAME_DEFINED: bool = true;
    const OPEN_DEFINED: bool = true;
    const CLOSE_DEFINED: bool = true;
    const READ_DEFINED: bool = true;
    const WRITE_DEFINED: bool = true;
    const FLUSH_DEFINED: bool = true;
    const GET_FILE_INFO_DEFINED: bool = true;
    const SET_BASIC_INFO_DEFINED: bool = true;
    const SET_FILE_SIZE_DEFINED: bool = true;
    const READ_DIRECTORY_DEFINED: bool = true;
    const CREATE_DEFINED: bool = true;
    const OVERWRITE_DEFINED: bool = true;

    // WinFsp rejects every open unless create, open and overwrite are defined.
    fn create(
        &self,
        _name: &U16CStr,
        _info: CreateFileInfo,
        _security: SecurityDescriptor,
    ) -> Result<(usize, FileInfo), NTSTATUS> {
        Err(STATUS_ACCESS_DENIED)
    }

    fn overwrite(
        &self,
        node: usize,
        _attributes: FileAttributes,
        _replace_attributes: bool,
        _allocation_size: u64,
    ) -> Result<FileInfo, NTSTATUS> {
        Ok(self.info(node))
    }

    fn get_volume_info(&self) -> Result<VolumeInfo, NTSTATUS> {
        VolumeInfo::new(self.disk.size(), 0, &U16String::from_str("Amiga"))
            .map_err(|_| STATUS_INVALID_PARAMETER)
    }

    fn get_security_by_name(
        &self,
        name: &U16CStr,
        _find_reparse_point: impl Fn() -> Option<FileAttributes>,
    ) -> Result<(FileAttributes, PSecurityDescriptor, bool), NTSTATUS> {
        let node = self.node(name)?;
        Ok((
            self.info(node).file_attributes(),
            (&self.security).into(),
            false,
        ))
    }

    fn open(
        &self,
        name: &U16CStr,
        _options: CreateOptions,
        _access: FileAccessRights,
    ) -> Result<(usize, FileInfo), NTSTATUS> {
        let node = self.node(name)?;
        Ok((node, self.info(node)))
    }

    fn close(&self, _node: usize) {}

    fn read(&self, node: usize, buf: &mut [u8], offset: u64) -> Result<usize, NTSTATUS> {
        if node != FILE {
            return Err(STATUS_FILE_IS_A_DIRECTORY);
        }
        if offset >= self.disk.size() {
            return Err(STATUS_END_OF_FILE);
        }
        let data = self.disk.read(offset, buf.len()).map_err(|e| status(&self.report, e))?;
        self.report.succeeded();
        buf[..data.len()].copy_from_slice(&data);
        Ok(data.len())
    }

    fn write(
        &self,
        node: usize,
        buf: &[u8],
        mode: WriteMode,
    ) -> Result<(usize, FileInfo), NTSTATUS> {
        if node != FILE {
            return Err(STATUS_FILE_IS_A_DIRECTORY);
        }
        let size = self.disk.size();
        let (offset, len) = match mode {
            WriteMode::Normal { offset } => (offset, buf.len()),
            WriteMode::ConstrainedIO { offset } if offset >= size => {
                return Ok((0, self.info(FILE)));
            }
            WriteMode::ConstrainedIO { offset } => {
                (offset, buf.len().min((size - offset) as usize))
            }
            WriteMode::WriteToEOF => return Err(STATUS_DISK_FULL),
        };
        self.disk.write(offset, &buf[..len]).map_err(|e| status(&self.report, e))?;
        self.report.succeeded();
        *self.mtime.lock().unwrap() = filetime_now();
        Ok((len, self.info(FILE)))
    }

    // Every write reached the backend before it was acknowledged.
    fn flush(&self, node: usize) -> Result<FileInfo, NTSTATUS> {
        Ok(self.info(node))
    }

    fn get_file_info(&self, node: usize) -> Result<FileInfo, NTSTATUS> {
        Ok(self.info(node))
    }

    fn set_basic_info(
        &self,
        node: usize,
        _attributes: FileAttributes,
        _creation_time: u64,
        _last_access_time: u64,
        last_write_time: u64,
        _change_time: u64,
    ) -> Result<FileInfo, NTSTATUS> {
        if last_write_time != 0 {
            *self.mtime.lock().unwrap() = last_write_time;
        }
        Ok(self.info(node))
    }

    fn set_file_size(
        &self,
        node: usize,
        new_size: u64,
        set_allocation_size: bool,
    ) -> Result<FileInfo, NTSTATUS> {
        let size = self.disk.size();
        let ok = node == FILE && (new_size == size || set_allocation_size && new_size >= size);
        if !ok {
            return Err(STATUS_INVALID_PARAMETER);
        }
        Ok(self.info(node))
    }

    fn read_directory(
        &self,
        node: usize,
        marker: Option<&U16CStr>,
        mut add_dir_info: impl FnMut(DirInfo) -> bool,
    ) -> Result<(), NTSTATUS> {
        if node != ROOT {
            return Err(STATUS_INVALID_PARAMETER);
        }
        if marker.is_none() {
            add_dir_info(DirInfo::from_str(self.info(FILE), self.report.file()));
        }
        Ok(())
    }
}

/// The upper-case letter of `X:` or `X:\`. WinFsp reads `X:\` as a directory.
fn drive_letter(dir: &Path) -> Option<u8> {
    match dir.as_os_str().as_encoded_bytes() {
        [l, b':'] | [l, b':', b'\\' | b'/'] if l.is_ascii_alphabetic() => Some(l.to_ascii_uppercase()),
        _ => None,
    }
}

/// The WinFsp mount point for `dir`: `X:` for a free drive letter, or the
/// absolute path of a directory that doesn't exist. The error is the text to
/// display.
pub fn mount_point(dir: &Path) -> Result<PathBuf, String> {
    if let Some(letter) = drive_letter(dir) {
        let drive = format!("{}:", letter as char);
        // SAFETY: GetLogicalDrives takes no arguments.
        let drives = unsafe { GetLogicalDrives() };
        if drives & 1 << (letter - b'A') != 0 {
            return Err(format!("{drive} is in use"));
        }
        return Ok(drive.into());
    }
    let failed = |e: io::Error| format!("{}: {}", dir.display(), text::os(&e));
    match std::fs::symlink_metadata(dir) {
        Ok(_) => Err(format!("{}: already exists", dir.display())),
        // A missing parent is ERROR_PATH_NOT_FOUND instead.
        Err(e) if e.raw_os_error() == Some(ERROR_FILE_NOT_FOUND as i32) => {
            std::path::absolute(dir).map_err(failed)
        }
        Err(e) => Err(failed(e)),
    }
}

/// WinFsp's longest IRP timeout, in milliseconds. A request that takes longer
/// fails.
const IRP_TIMEOUT: u32 = 600_000;

/// Mounts the disk's file at `mount_point`, from `mount_point()`, and serves
/// it until Ctrl-C or the end of the session. The error is the text to display.
pub fn mount(disk: Arc<Disk>, read_only: bool, report: Arc<Report>, mount_point: &Path) -> Result<(), String> {
    let cannot_mount = |e: io::Error| report.cannot_mount(&text::os(&e));
    winfsp_wrs::init().map_err(|e| cannot_mount(io::Error::other(e)))?;
    let security =
        SecurityDescriptor::from_wstr(u16cstr!("O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;WD)"))
            .map_err(|e| cannot_mount(io::Error::other(e)))?;
    let now = filetime_now();
    let fs = DiskFs {
        disk: disk.clone(),
        report: report.clone(),
        read_only,
        security,
        created: now,
        mtime: Mutex::new(now),
    };
    let mut params = Params::default();
    params
        .volume_params
        .set_sector_size(512)
        .set_sectors_per_allocation_unit(1)
        .set_volume_creation_time(now)
        .set_case_preserved_names(true)
        .set_unicode_on_disk(true)
        .set_post_cleanup_when_modified_only(true)
        .set_read_only_volume(read_only)
        .set_file_info_timeout(1000)
        .set_irp_timeout(IRP_TIMEOUT);
    let _ = params
        .volume_params
        .set_file_system_name(u16cstr!("or-dm"));
    let mountpoint = U16CString::from_os_str(mount_point.as_os_str())
        .map_err(|e| cannot_mount(io::Error::other(e)))?;
    let fs = FileSystem::start(params, Some(&mountpoint), fs)
        .map_err(|s| report.cannot_mount(&format!("WinFsp returned NTSTATUS {s:#x}")))?;
    report.mounted();
    while !stop::requested() && !disk.has_ended() {
        thread::sleep(Duration::from_millis(100));
    }
    if disk.has_ended() {
        report.ended(&disk.wait_ended());
    }
    fs.stop();
    report.unmounted();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_drive_letter_with_or_without_its_backslash() {
        assert_eq!(drive_letter(Path::new("x:")), Some(b'X'));
        assert_eq!(drive_letter(Path::new("X:\\")), Some(b'X'));
        assert_eq!(drive_letter(Path::new("X:/")), Some(b'X'));
    }

    #[test]
    fn a_directory_is_not_a_drive_letter() {
        for dir in ["X", "XY:", "X:\\mnt", "mnt", "1:"] {
            assert_eq!(drive_letter(Path::new(dir)), None, "{dir}");
        }
    }
}

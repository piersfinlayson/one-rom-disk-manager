//! Byte-addressed access to a sector backend.
//!
//! The sectors used most recently are kept in memory, up to `CACHE_SECTORS`. A
//! write returns only once the backend has written every sector it covers.
//! Calls are serialised so a partial-sector write cannot interleave with
//! another call. Once the backend has ended, the cache is discarded and every
//! call fails. When the backend reports that the disk was changed or taken
//! out, the cache is discarded, and every read and write fails until
//! `take_changed`, so nothing meant for the old disk reaches the new one. A
//! MEDIA_CHANGED notification discards the cache, so the next read goes to
//! the drive and fails with MEDIA_CHANGED there.

use crate::system::Machine;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use crate::backend::{Backend, Ended, Fault, Media};
use crate::layout::Layout;
use crate::pipe::Drive;

const CACHE_BYTES: usize = 64 << 20;

pub struct Disk {
    sector: usize,
    size: AtomicU64,
    source: String,
    floppy: Option<String>,
    ended: Arc<Ended>,
    /// Set when the backend reports a disk change, until `take_changed`.
    changed: AtomicBool,
    /// Ends the backend when the disk is changed.
    end_on_change: AtomicBool,
    inner: Mutex<Inner>,
}

struct Inner {
    sector: usize,
    backend: Box<dyn Backend>,
    cache: Cache,
}

impl Disk {
    pub fn new(backend: Box<dyn Backend>) -> Self {
        let sectors = CACHE_BYTES / backend.sector_size();
        Self::with_cache(backend, sectors)
    }

    fn with_cache(backend: Box<dyn Backend>, cache_sectors: usize) -> Self {
        let sector = backend.sector_size();
        Self {
            sector,
            size: AtomicU64::new(backend.sector_count() * sector as u64),
            source: backend.source(),
            floppy: backend.floppy().map(str::to_string),
            ended: backend.ended(),
            changed: AtomicBool::new(false),
            end_on_change: AtomicBool::new(false),
            inner: Mutex::new(Inner {
                sector,
                backend,
                cache: Cache::new(cache_sectors),
            }),
        }
    }

    pub fn sector_size(&self) -> usize {
        self.sector
    }

    pub fn layout(&self) -> Option<Layout> {
        self.inner.lock().unwrap().backend.layout()
    }

    pub fn layouts(&self) -> Vec<Layout> {
        self.inner.lock().unwrap().backend.layouts()
    }

    pub fn supports(&self, message_type: u8) -> bool {
        self.inner.lock().unwrap().backend.supports(message_type)
    }

    /// Size in bytes.
    pub fn size(&self) -> u64 {
        self.size.load(Ordering::SeqCst)
    }

    pub fn source(&self) -> &str {
        &self.source
    }

    pub fn floppy(&self) -> Option<&str> {
        self.floppy.as_deref()
    }

    /// Makes a disk change end the backend, for a mount, whose size and
    /// contents can't change under it.
    pub fn end_on_change(&self) {
        self.end_on_change.store(true, Ordering::SeqCst);
    }

    /// Whether the disk has changed since the last call. Reads and writes work
    /// again afterwards.
    pub fn take_changed(&self) -> bool {
        self.changed.swap(false, Ordering::SeqCst)
    }

    /// The media in the drive, queried from the drive. A change found here is
    /// recorded for `take_changed` and the drive queried again.
    pub fn media(&self) -> io::Result<Media> {
        let mut inner = self.inner.lock().unwrap();
        self.check(&mut inner, Ok(()))?;
        inner.discard_if_changed();
        let mut r = inner.backend.media();
        if r.as_ref().is_err_and(|e| Fault::of(e) == Some(Fault::MediaChanged)) {
            let _ = self.check(&mut inner, r.map(|_| ()));
            r = inner.backend.media();
        }
        self.size.store(inner.backend.sector_count() * self.sector as u64, Ordering::SeqCst);
        match r {
            Ok(m) => self.check(&mut inner, Ok(())).map(|_| m),
            Err(e) => Err(self.check(&mut inner, Err(e)).unwrap_err()),
        }
    }

    /// Calls `f` with the backend, for sector copies that bypass the cache.
    /// The cache is discarded first.
    pub fn raw<T>(&self, f: impl FnOnce(&mut dyn Backend) -> io::Result<T>) -> io::Result<T> {
        let mut inner = self.lock()?;
        inner.cache.clear();
        let r = f(inner.backend.as_mut());
        self.size.store(inner.backend.sector_count() * self.sector as u64, Ordering::SeqCst);
        match r {
            Ok(v) => self.check(&mut inner, Ok(())).map(|_| v),
            Err(e) => Err(self.check(&mut inner, Err(e)).unwrap_err()),
        }
    }

    /// Whether the disk in a drive with its own DOS has been changed. If it has,
    /// the cache is discarded.
    pub fn disk_changed(&self) -> io::Result<bool> {
        let mut inner = self.lock()?;
        let r = inner.backend.disk_changed();
        if !matches!(r, Ok(false)) {
            inner.cache.clear();
        }
        match r {
            Ok(changed) => self.check(&mut inner, Ok(())).map(|_| changed),
            Err(e) => Err(self.check(&mut inner, Err(e)).unwrap_err()),
        }
    }

    /// Has the check for a changed disk before the first write compare a sector with what was
    /// read from it, if that is in the cache.
    pub fn compare(&self, lba: u64) {
        let inner = &mut *self.inner.lock().unwrap();
        if let Some(data) = inner.cache.get(lba) {
            inner.backend.compare(lba, data);
        }
    }

    /// Fails with `Fault::MediaChanged` if the disk was changed during the last write.
    pub fn check_disk(&self) -> io::Result<()> {
        let mut inner = self.lock()?;
        let r = inner.backend.check_disk();
        self.check(&mut inner, r)
    }

    /// The ID in the headers of the disk's sectors. None for an image file.
    pub fn sector_id(&self) -> io::Result<Option<[u8; 2]>> {
        let mut inner = self.lock()?;
        match inner.backend.sector_id() {
            Err(e) if e.kind() == io::ErrorKind::Unsupported => Ok(None),
            r => r.map(Some),
        }
    }

    pub fn machine(&self) -> Option<Machine> {
        self.inner.lock().unwrap().backend.machine()
    }

    pub fn drive(&self) -> Option<Drive> {
        self.inner.lock().unwrap().backend.drive().cloned()
    }

    /// Discards the cache, for a drive that doesn't detect a disk change.
    pub fn forget(&self) {
        self.inner.lock().unwrap().cache.clear();
    }

    pub fn has_ended(&self) -> bool {
        self.ended.reason().is_some()
    }

    /// Blocks until the backend has ended, discards the cache and returns the
    /// reason.
    pub fn wait_ended(&self) -> String {
        let reason = self.ended.wait();
        self.inner.lock().unwrap().cache.clear();
        reason
    }

    /// Reads up to `len` bytes from `offset`. The result is short at the end of
    /// the disk.
    pub fn read(&self, offset: u64, len: usize) -> io::Result<Vec<u8>> {
        let mut inner = self.lock()?;
        let ss = self.sector as u64;
        let end = offset.saturating_add(len as u64).min(self.size());
        if offset >= end {
            return Ok(Vec::new());
        }
        let first = offset / ss;
        let last = (end - 1) / ss;
        let mut buf = vec![0u8; ((last - first + 1) * ss) as usize];
        let r = inner.fill(first, &mut buf);
        self.check(&mut inner, r)?;
        let at = (offset - first * ss) as usize;
        buf.truncate(at + (end - offset) as usize);
        buf.drain(..at);
        Ok(buf)
    }

    /// Reads `sectors` into memory, those next to each other in one request, when `next` isn't
    /// there and its entire track won't be read. The error of a sector that can't be read is
    /// returned when it's read by itself.
    pub fn read_ahead(&self, next: u64, sectors: impl Iterator<Item = u64>) -> io::Result<()> {
        let mut inner = self.lock()?;
        let (max, whole) = (inner.backend.max_sectors(), inner.backend.track_of(next).is_some());
        if inner.cache.contains(next) || max == 1 || whole {
            return Ok(());
        }
        let r = inner.read_ahead(sectors);
        self.check(&mut inner, r)
    }

    /// Writes `data` at `offset`. A sector only partly covered is read first and
    /// the rest of it written back unchanged.
    pub fn write(&self, offset: u64, data: &[u8]) -> io::Result<()> {
        let mut inner = self.lock()?;
        let ss = self.sector as u64;
        if data.is_empty() {
            return Ok(());
        }
        let end = offset
            .checked_add(data.len() as u64)
            .filter(|&end| end <= self.size())
            .ok_or_else(|| io::Error::from(io::ErrorKind::FileTooLarge))?;
        let first = offset / ss;
        let last = (end - 1) / ss;
        let r = inner.write(first, last, offset - first * ss, data);
        self.check(&mut inner, r)
    }

    /// Writes whole sectors by LBA, in any order. After an error any of them can have been
    /// written.
    pub fn write_sectors(&self, sectors: &BTreeMap<u64, &[u8]>) -> io::Result<()> {
        let mut inner = self.lock()?;
        let count = self.size() / self.sector as u64;
        if sectors.last_key_value().is_some_and(|(&n, _)| n >= count) {
            return Err(io::ErrorKind::FileTooLarge.into());
        }
        let r = inner.write_sectors(sectors);
        self.check(&mut inner, r)
    }

    fn lock(&self) -> io::Result<std::sync::MutexGuard<'_, Inner>> {
        let mut inner = self.inner.lock().unwrap();
        self.check(&mut inner, Ok(()))?;
        if self.changed.load(Ordering::SeqCst) {
            return Err(Fault::MediaChanged.error());
        }
        inner.discard_if_changed();
        Ok(inner)
    }

    /// Replaces the result of a call with the reason the backend ended, if it
    /// has, and discards the cache. A disk changed or taken out also discards
    /// the cache.
    fn check(&self, inner: &mut Inner, r: io::Result<()>) -> io::Result<()> {
        if let Err(e) = &r {
            match Fault::of(e) {
                Some(Fault::MediaChanged) => {
                    inner.cache.clear();
                    self.changed.store(true, Ordering::SeqCst);
                    if self.end_on_change.load(Ordering::SeqCst) {
                        self.ended.set(format!("{}: disk changed", self.source));
                    }
                }
                Some(Fault::NoMedia) => inner.cache.clear(),
                _ => {}
            }
        }
        match self.ended.reason() {
            Some(reason) => {
                inner.cache.clear();
                Err(io::Error::new(io::ErrorKind::NotConnected, reason))
            }
            None => r,
        }
    }
}

impl Inner {
    fn discard_if_changed(&mut self) {
        if self.backend.take_media_changed() {
            self.cache.clear();
        }
    }

    /// Fills `buf` from the sectors starting at `first`, reading the sectors
    /// that aren't cached in as few backend calls as possible.
    fn fill(&mut self, first: u64, buf: &mut [u8]) -> io::Result<()> {
        let ss = self.sector;
        let max = self.backend.max_sectors() as u64;
        let last = first + (buf.len() / ss) as u64 - 1;
        let at = |lba: u64| (lba - first) as usize * ss;
        let mut lba = first;
        while lba <= last {
            if let Some(sector) = self.cache.get(lba) {
                buf[at(lba)..at(lba + 1)].copy_from_slice(sector);
                lba += 1;
                continue;
            }
            if let Some(track) = self.backend.track_of(lba).filter(|t| !self.cache.bad_tracks.contains(&t.start)) {
                let mut all = vec![0; (track.end - track.start) as usize * ss];
                match self.backend.read(track.start, &mut all) {
                    Ok(()) => {
                        for (i, sector) in all.chunks(ss).enumerate() {
                            if !self.cache.contains(track.start + i as u64) {
                                self.cache.insert(track.start + i as u64, sector);
                            }
                        }
                        continue;
                    }
                    // One of its sectors can't be read, so only the requested ones are.
                    Err(e) if matches!(Fault::of(&e), Some(Fault::Drive { .. })) => {
                        self.cache.bad_tracks.insert(track.start);
                    }
                    Err(e) => return Err(e),
                }
            }
            let mut n = 1;
            while lba + n <= last && n < max && !self.cache.contains(lba + n) {
                n += 1;
            }
            let run = &mut buf[at(lba)..at(lba + n)];
            self.backend.read(lba, run)?;
            for (i, sector) in run.chunks(ss).enumerate() {
                self.cache.insert(lba + i as u64, sector);
            }
            lba += n;
        }
        Ok(())
    }

    fn read_ahead(&mut self, sectors: impl Iterator<Item = u64>) -> io::Result<()> {
        let ss = self.sector;
        let wanted: Vec<u64> = sectors.filter(|n| !self.cache.contains(*n) && !self.cache.alone.contains(n)).collect();
        for run in wanted.chunk_by(|a, b| a + 1 == *b).filter(|r| r.len() > 1) {
            let mut data = vec![0; run.len() * ss];
            match self.backend.read(run[0], &mut data) {
                Ok(()) => run.iter().zip(data.chunks(ss)).for_each(|(&n, sector)| self.cache.insert(n, sector)),
                Err(e) if matches!(Fault::of(&e), Some(Fault::Drive { .. })) => self.cache.alone.extend(run),
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    /// Writes `data` at byte `at` of sector `first`, covering up to sector
    /// `last`.
    fn write(&mut self, first: u64, last: u64, at: u64, data: &[u8]) -> io::Result<()> {
        let ss = self.sector;
        let mut buf = vec![0u8; (last - first + 1) as usize * ss];
        if at != 0 {
            self.fill(first, &mut buf[..ss])?;
        }
        if !(at + data.len() as u64).is_multiple_of(ss as u64) {
            let n = buf.len();
            self.fill(last, &mut buf[n - ss..])?;
        }
        buf[at as usize..at as usize + data.len()].copy_from_slice(data);

        self.write_sectors(&(first..).zip(buf.chunks(ss)).collect())
    }

    fn write_sectors(&mut self, sectors: &BTreeMap<u64, &[u8]>) -> io::Result<()> {
        let r = self.backend.write_sectors(sectors);
        for (&lba, data) in sectors {
            match r {
                Ok(()) => self.cache.insert(lba, data),
                Err(_) => self.cache.remove(lba),
            }
        }
        r
    }
}

/// Sectors by LBA. The least recently used sector is dropped when the cache is
/// full.
struct Cache {
    limit: usize,
    sectors: HashMap<u64, (Box<[u8]>, u64)>,
    by_use: BTreeMap<u64, u64>,
    next_use: u64,
    /// The first sector of each track that couldn't be read at once.
    bad_tracks: HashSet<u64>,
    /// The sectors of each run that couldn't be read at once.
    alone: HashSet<u64>,
}

impl Cache {
    fn new(limit: usize) -> Self {
        Self {
            limit,
            sectors: HashMap::new(),
            by_use: BTreeMap::new(),
            next_use: 0,
            bad_tracks: HashSet::new(),
            alone: HashSet::new(),
        }
    }

    fn contains(&self, lba: u64) -> bool {
        self.sectors.contains_key(&lba)
    }

    fn get(&mut self, lba: u64) -> Option<&[u8]> {
        let (data, used) = self.sectors.get_mut(&lba)?;
        self.by_use.remove(used);
        *used = self.next_use;
        self.by_use.insert(self.next_use, lba);
        self.next_use += 1;
        Some(data)
    }

    fn insert(&mut self, lba: u64, data: &[u8]) {
        self.remove(lba);
        if self.sectors.len() >= self.limit
            && let Some((_, oldest)) = self.by_use.pop_first()
        {
            self.sectors.remove(&oldest);
        }
        self.sectors.insert(lba, (data.into(), self.next_use));
        self.by_use.insert(self.next_use, lba);
        self.next_use += 1;
    }

    fn remove(&mut self, lba: u64) {
        if let Some((_, used)) = self.sectors.remove(&lba) {
            self.by_use.remove(&used);
        }
    }

    fn clear(&mut self) {
        self.sectors = HashMap::new();
        self.by_use.clear();
        self.bad_tracks.clear();
        self.alone.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::layout::HARD_DISK_SECTOR as SECTOR_SIZE;
    use std::sync::{Arc, Mutex};

    #[derive(Default)]
    struct Log {
        reads: Vec<(u64, usize)>,
        writes: Vec<(u64, usize)>,
        fail_writes: bool,
    }

    /// A backend over a byte vector that records every call.
    struct MemBackend {
        data: Shared<Vec<u8>>,
        log: Shared<Log>,
        max: u32,
        ended: Arc<Ended>,
    }

    type Shared<T> = Arc<Mutex<T>>;

    fn setup(sectors: usize, max: u32) -> (Disk, Shared<Vec<u8>>, Shared<Log>) {
        let (disk, data, log, _) = setup_with_cache(sectors, max, 1024);
        (disk, data, log)
    }

    fn setup_with_cache(
        sectors: usize,
        max: u32,
        cache: usize,
    ) -> (Disk, Shared<Vec<u8>>, Shared<Log>, Arc<Ended>) {
        let bytes = (0..sectors * SECTOR_SIZE)
            .map(|i| (i * 7 + i / 512) as u8)
            .collect();
        let data = Arc::new(Mutex::new(bytes));
        let log = Arc::new(Mutex::new(Log::default()));
        let ended = Arc::new(Ended::default());
        let backend = MemBackend {
            data: data.clone(),
            log: log.clone(),
            max,
            ended: ended.clone(),
        };
        (Disk::with_cache(Box::new(backend), cache), data, log, ended)
    }

    impl Backend for MemBackend {
        fn source(&self) -> String {
            "mem".into()
        }
        fn sector_size(&self) -> usize {
            SECTOR_SIZE
        }
        fn sector_count(&self) -> u64 {
            (self.data.lock().unwrap().len() / SECTOR_SIZE) as u64
        }
        fn max_sectors(&self) -> u32 {
            self.max
        }
        fn read(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()> {
            assert_eq!(buf.len() % SECTOR_SIZE, 0);
            assert!(buf.len() / SECTOR_SIZE <= self.max as usize);
            self.log
                .lock()
                .unwrap()
                .reads
                .push((lba, buf.len() / SECTOR_SIZE));
            let at = lba as usize * SECTOR_SIZE;
            buf.copy_from_slice(&self.data.lock().unwrap()[at..at + buf.len()]);
            Ok(())
        }
        fn write(&mut self, lba: u64, buf: &[u8]) -> io::Result<()> {
            assert_eq!(buf.len() % SECTOR_SIZE, 0);
            assert!(buf.len() / SECTOR_SIZE <= self.max as usize);
            let mut log = self.log.lock().unwrap();
            log.writes.push((lba, buf.len() / SECTOR_SIZE));
            if log.fail_writes {
                return Err(io::Error::other("device failed"));
            }
            let at = lba as usize * SECTOR_SIZE;
            self.data.lock().unwrap()[at..at + buf.len()].copy_from_slice(buf);
            Ok(())
        }
        fn ended(&self) -> Arc<Ended> {
            self.ended.clone()
        }
    }

    #[test]
    fn read_matches_backend_at_any_offset() {
        let (disk, data, _) = setup(16, 64);
        let expect = data.lock().unwrap().clone();
        for (off, len) in [
            (0, 1),
            (1, 511),
            (511, 2),
            (100, 3000),
            (0, 8192),
            (8000, 192),
        ] {
            assert_eq!(
                disk.read(off, len).unwrap(),
                &expect[off as usize..off as usize + len]
            );
        }
    }

    #[test]
    fn read_is_short_at_end_of_disk() {
        let (disk, _, _) = setup(4, 64);
        assert_eq!(disk.read(2000, 100).unwrap().len(), 48);
        assert!(disk.read(2048, 100).unwrap().is_empty());
        assert!(disk.read(u64::MAX, 100).unwrap().is_empty());
    }

    #[test]
    fn second_read_comes_from_cache() {
        let (disk, _, log) = setup(16, 64);
        disk.read(0, 4096).unwrap();
        disk.read(100, 1000).unwrap();
        assert_eq!(log.lock().unwrap().reads, [(0, 8)]);
    }

    #[test]
    fn uncached_sectors_are_read_in_runs() {
        let (disk, _, log) = setup(16, 64);
        disk.read(2 * 512, 512).unwrap();
        disk.read(5 * 512, 512).unwrap();
        log.lock().unwrap().reads.clear();
        disk.read(0, 8 * 512).unwrap();
        assert_eq!(log.lock().unwrap().reads, [(0, 2), (3, 2), (6, 2)]);
    }

    #[test]
    fn reads_and_writes_are_split_at_max_sectors() {
        let (disk, _, log) = setup(16, 3);
        disk.read(0, 8 * 512).unwrap();
        disk.write(0, &[1; 7 * 512]).unwrap();
        let log = log.lock().unwrap();
        assert_eq!(log.reads, [(0, 3), (3, 3), (6, 2)]);
        assert_eq!(log.writes, [(0, 3), (3, 3), (6, 1)]);
    }

    #[test]
    fn partial_write_keeps_rest_of_sector() {
        let (disk, data, log) = setup(4, 64);
        let mut expect = data.lock().unwrap().clone();
        disk.write(510, &[0xAA; 4]).unwrap();
        expect[510..514].fill(0xAA);
        assert_eq!(*data.lock().unwrap(), expect);
        let log = log.lock().unwrap();
        assert_eq!(log.reads, [(0, 1), (1, 1)]);
        assert_eq!(log.writes, [(0, 2)]);
    }

    #[test]
    fn whole_sector_write_does_not_read() {
        let (disk, _, log) = setup(4, 64);
        disk.write(512, &[0x55; 1024]).unwrap();
        assert!(log.lock().unwrap().reads.is_empty());
    }

    #[test]
    fn write_reaches_backend_before_returning_and_updates_cache() {
        let (disk, data, log) = setup(4, 64);
        disk.read(0, 2048).unwrap();
        disk.write(700, b"hello").unwrap();
        assert_eq!(&data.lock().unwrap()[700..705], b"hello");
        assert_eq!(disk.read(698, 9).unwrap()[2..7], *b"hello");
        assert_eq!(log.lock().unwrap().reads.len(), 1);
    }

    #[test]
    fn failed_write_drops_cached_sectors() {
        let (disk, data, log) = setup(4, 64);
        disk.read(0, 2048).unwrap();
        log.lock().unwrap().fail_writes = true;
        assert!(disk.write(512, &[0; 512]).is_err());
        log.lock().unwrap().fail_writes = false;
        log.lock().unwrap().reads.clear();
        data.lock().unwrap()[512] = 0x42;
        assert_eq!(disk.read(512, 1).unwrap(), [0x42]);
        assert_eq!(log.lock().unwrap().reads, [(1, 1)]);
    }

    #[test]
    fn write_past_end_fails_without_writing() {
        let (disk, _, log) = setup(4, 64);
        assert!(disk.write(2047, &[0; 2]).is_err());
        assert!(disk.write(u64::MAX, &[0; 2]).is_err());
        assert!(log.lock().unwrap().writes.is_empty());
    }

    #[test]
    fn least_recently_used_sector_is_dropped() {
        let (disk, _, log, _) = setup_with_cache(8, 64, 3);
        disk.read(0, 3 * 512).unwrap();
        disk.read(0, 1).unwrap();
        disk.read(3 * 512, 1).unwrap();
        log.lock().unwrap().reads.clear();
        disk.read(0, 1).unwrap();
        disk.read(2 * 512, 1).unwrap();
        disk.read(3 * 512, 1).unwrap();
        assert!(log.lock().unwrap().reads.is_empty());
        disk.read(512, 1).unwrap();
        assert_eq!(log.lock().unwrap().reads, [(1, 1)]);
    }

    #[test]
    fn read_longer_than_cache_is_correct() {
        let (disk, data, _, _) = setup_with_cache(16, 4, 2);
        let expect = data.lock().unwrap().clone();
        assert_eq!(disk.read(100, 7000).unwrap(), &expect[100..7100]);
        disk.write(300, &[9; 6000]).unwrap();
        assert_eq!(disk.read(0, 8192).unwrap(), data.lock().unwrap()[..8192]);
    }

    #[test]
    fn ended_backend_fails_every_call_and_cache_is_discarded() {
        let (disk, _, log, ended) = setup_with_cache(4, 64, 64);
        disk.read(0, 2048).unwrap();
        ended.set("gone".into());
        let e = disk.read(0, 1).unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::NotConnected);
        assert_eq!(e.to_string(), "gone");
        assert!(disk.write(0, &[0; 512]).is_err());
        assert_eq!(disk.wait_ended(), "gone");
        assert!(disk.inner.lock().unwrap().cache.sectors.is_empty());
        assert_eq!(log.lock().unwrap().reads.len(), 1);
        assert!(log.lock().unwrap().writes.is_empty());
    }
}

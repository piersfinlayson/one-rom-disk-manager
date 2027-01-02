//! A disk that records the order its sectors are written in, for the tests of a change that
//! stops half way.

use std::collections::BTreeMap;
use std::io;
use std::sync::{Arc, Mutex};

use crate::backend::{Backend, Ended};
use crate::layout::Layout;

/// The sectors of each request, by number, and what was written.
pub type Writes = Arc<Mutex<Vec<Vec<(u64, Vec<u8>)>>>>;

pub struct Recording {
    pub inner: Box<dyn Backend>,
    pub writes: Writes,
}

impl Backend for Recording {
    fn source(&self) -> String {
        self.inner.source()
    }

    fn sector_size(&self) -> usize {
        self.inner.sector_size()
    }

    fn sector_count(&self) -> u64 {
        self.inner.sector_count()
    }

    fn max_sectors(&self) -> u32 {
        self.inner.max_sectors()
    }

    fn layout(&self) -> Option<Layout> {
        self.inner.layout()
    }

    fn read(&mut self, lba: u64, buf: &mut [u8]) -> io::Result<()> {
        self.inner.read(lba, buf)
    }

    fn write(&mut self, lba: u64, buf: &[u8]) -> io::Result<()> {
        self.inner.write(lba, buf)?;
        let sectors = (lba..).zip(buf.chunks(self.sector_size()));
        self.writes.lock().unwrap().push(sectors.map(|(n, s)| (n, s.to_vec())).collect());
        Ok(())
    }

    fn write_sectors(&mut self, sectors: &BTreeMap<u64, &[u8]>) -> io::Result<()> {
        self.inner.write_sectors(sectors)?;
        self.writes.lock().unwrap().push(sectors.iter().map(|(&n, s)| (n, s.to_vec())).collect());
        Ok(())
    }

    fn ended(&self) -> Arc<Ended> {
        self.inner.ended()
    }
}

/// Runs `change` on the image in `path`. Calls `check` with `path` holding what can be on
/// the disk if it stops: before each request, and after each sector of one. The sectors of a
/// request are written from either end, as a disk can write them in any order. `path` ends
/// with all of them.
pub fn after_each_write(path: &std::path::Path, backend: impl FnOnce() -> Box<dyn Backend>, change: impl FnOnce(Box<dyn Backend>), mut check: impl FnMut(usize)) {
    let before = std::fs::read(path).unwrap();
    let writes = Writes::default();
    change(Box::new(Recording { inner: backend(), writes: writes.clone() }));
    let writes = std::mem::take(&mut *writes.lock().unwrap());
    assert!(!writes.is_empty(), "the change wrote nothing");
    let after = std::fs::read(path).unwrap();
    let put = |image: &mut [u8], (n, data): &(u64, Vec<u8>)| image[*n as usize * data.len()..][..data.len()].copy_from_slice(data);
    let mut check = |image: &[u8], done| {
        std::fs::write(path, image).unwrap();
        check(done);
    };
    let mut image = before;
    let mut done = 0;
    check(&image, done);
    for request in &writes {
        if request.len() > 1 {
            let mut other = image.clone();
            for (n, sector) in request.iter().rev().enumerate().take(request.len() - 1) {
                put(&mut other, sector);
                check(&other, done + n + 1);
            }
        }
        for sector in request {
            put(&mut image, sector);
            done += 1;
            check(&image, done);
        }
    }
    assert_eq!(image, after, "a write wasn't recorded");
    std::fs::write(path, after).unwrap();
}

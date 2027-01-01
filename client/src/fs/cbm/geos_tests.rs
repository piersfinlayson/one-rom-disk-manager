//! Tests on GEOS's own disks and a Convert file from the GEOS Convert program.
//! They aren't in the repo. `GEOS_DIR` is the directory with them:
//!
//! - `geos20/GEOS64.D64`, `APPS64.D64`, `WRUTIL64.D64` and `SPELL64.D64`
//! - `funet/convert2.5.cvt`

use super::*;

/// A file from GEOS_DIR.
fn geos(file: &str) -> Vec<u8> {
    let Some(dir) = std::env::var_os("GEOS_DIR") else {
        panic!("GEOS_DIR isn't set. Set it to the directory with geos20 and funet");
    };
    let path = PathBuf::from(dir).join(file);
    std::fs::read(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

/// Every part of a GEOS file, read without the code under test.
#[derive(Debug, PartialEq)]
struct Parts {
    /// The directory entry, without the places of the other parts.
    entry: Vec<u8>,
    icon: Vec<u8>,
    /// The contents of each record, or of a file without them. A missing record
    /// has the two bytes it has in the file's index.
    contents: Vec<Result<Vec<u8>, (u8, u8)>>,
}

fn parts(f: &Format, image: &[u8]) -> BTreeMap<Vec<u8>, Parts> {
    let raw = Raw { image, layout: f.layout().unwrap() };
    let contents = |t: u8, s: u8| {
        let chain = raw.chain(t, s);
        let data = chain.iter().flat_map(|&(t, s)| {
            let b = raw.sector(t, s);
            let end = if b[0] == 0 { b[1] as usize + 1 } else { SECTOR };
            b[2..end].to_vec()
        });
        data.collect::<Vec<u8>>()
    };
    let entries = raw.directory(f.track as u8).0;
    let files = entries.iter().map(|e| {
        let mut entry = e[2..].to_vec();
        entry[1..3].fill(0);
        entry[0x13..0x15].fill(0);
        let contents = match e[23] {
            1 => {
                let index = raw.sector(e[3], e[4])[2..].chunks(2);
                index.map(|r| if r[0] == 0 { Err((r[0], r[1])) } else { Ok(contents(r[0], r[1])) }).collect()
            }
            _ => vec![Ok(contents(e[3], e[4]))],
        };
        (e[5..21].to_vec(), Parts { entry, icon: raw.sector(e[21], e[22])[2..].to_vec(), contents })
    });
    files.collect()
}

#[test]
#[ignore = "needs GEOS_DIR"]
fn geos_disks_copy_as_convert_files() {
    for file in ["GEOS64", "APPS64", "WRUTIL64", "SPELL64"] {
        let image = geos(&format!("geos20/{file}.D64"));
        let want = parts(&FORMATS[0], &image);
        let mut from = Memory(Arc::new(Mutex::new(image))).open(&FORMATS[0]);
        let list = from.list(&[]).unwrap();
        assert_eq!(list.len(), want.len());
        for f in FORMATS {
            let m = blank(f, b"COPY", *b"CO");
            let mut to = m.open(f);
            for e in &list {
                let cvt = read(&mut from, &[&e.name]);
                let (name, a) = convert::file(&cvt).unwrap();
                assert_eq!((&name, &a), (&e.name, cbm(e)), "{file}");
                assert!(e.attributes.date().is_some(), "{file} {name}");
                create(&mut to, &[&name], &cvt, &fs::Attributes::Cbm(a));
                assert!(read(&mut to, &[&name]) == cvt, "{file} {name}");
            }
            assert_eq!(check(f, &m), 0);
            let got = parts(f, &m.bytes());
            for (name, want) in &want {
                assert!(got[name] == *want, "{file} {:?} on a {}", String::from_utf8_lossy(name), f.layout);
            }
            for e in &list {
                to.delete(&[&e.name]).unwrap();
            }
            assert_eq!(check(f, &m), 0);
            assert!(to.list(&[]).unwrap().is_empty());
        }
    }
}

/// Convert's file of itself, and the program on the GEOS disk it is from.
#[test]
#[ignore = "needs GEOS_DIR"]
fn geos_convert_file() {
    /// Where the signature has the type of the Convert file itself.
    const TYPE: std::ops::Range<usize> = 0x1E..0x21;
    let mut cvt = geos("funet/convert2.5.cvt");
    let f = &FORMATS[0];
    let disk = Memory(Arc::new(Mutex::new(geos("geos20/GEOS64.D64"))));
    let (name, a) = convert::file(&cvt).unwrap();
    let m = blank(f, b"COPY", *b"CO");
    let mut fs = m.open(f);
    create(&mut fs, &[&name], &cvt, &fs::Attributes::Cbm(a));
    assert_eq!(check(f, &m), 0);
    assert_eq!(&cvt[TYPE], b"SEQ");
    cvt[TYPE].copy_from_slice(b"PRG");
    assert!(read(&mut fs, &[&name]) == cvt);
    assert!(read(&mut disk.open(f), &[&name]) == cvt);
}

/// The only sector used on GEOS's disks that no file has is the border.
#[test]
#[ignore = "needs GEOS_DIR"]
fn geos_disks_validate_unchanged() {
    for file in ["GEOS64", "APPS64", "WRUTIL64", "SPELL64"] {
        let f = &FORMATS[0];
        let image = geos(&format!("geos20/{file}.D64"));
        let m = Memory(Arc::new(Mutex::new(image.clone())));
        assert_eq!(check(f, &m), 1, "{file}");
        m.open(f).validate().unwrap();
        assert!(m.bytes() == image, "{file}");
        spoil_maps(f, &m, |_| 0xFF);
        m.open(f).validate().unwrap();
        assert!(m.bytes() == image, "{file}");
    }
}

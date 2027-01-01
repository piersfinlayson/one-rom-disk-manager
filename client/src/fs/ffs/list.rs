//! A directory as AmigaDOS's `List` displays it. Workbench 3.1's was checked in
//! MAME.

use chrono::NaiveDate;

use crate::fs::{Attributes, DateStamp, Entry, Kind};

/// `2 files` or `1 file`. None for 0.
fn count(n: usize, one: &str, many: &str) -> Option<String> {
    (n > 0).then(|| format!("{n} {}", if n == 1 { one } else { many }))
}

/// A date, which is a word when it is within a week of today.
fn date(d: DateStamp, today: NaiveDate) -> String {
    let d = d.to_local();
    let day = match (today - d.date()).num_days() {
        ..-1 => "Future".to_string(),
        -1 => "Tomorrow".to_string(),
        0 => "Today".to_string(),
        1 => "Yesterday".to_string(),
        2..=7 => d.format("%A").to_string(),
        _ => d.format("%d-%b-%y").to_string(),
    };
    format!("{day:<9} {}", d.format("%H:%M:%S"))
}

/// The lines `List` displays for `entries`. `path` is the directory as it was
/// typed. List leaves out its first line when none was.
pub fn list(path: &str, entries: &[Entry], today: NaiveDate) -> Vec<String> {
    if entries.is_empty() {
        return vec![format!("Directory \"{path}\" is empty")];
    }
    let mut lines = Vec::new();
    if !path.is_empty() {
        lines.push(format!("Directory \"{path}\" on {}", today.format("%A %d-%b-%y")));
    }
    let (mut dirs, mut blocks) = (0, 0);
    for e in entries {
        let Attributes::Amiga(a) = &e.attributes else { continue };
        let dir = matches!(e.kind, Kind::Dir | Kind::HardLink { dir: true });
        dirs += dir as usize;
        // List works out the blocks from the size, whatever the filesystem.
        blocks += e.size / 512 + 2;
        let size = match e.kind {
            _ if dir => "Dir".to_string(),
            Kind::SoftLink => "SoftLink".to_string(),
            _ if e.size == 0 => "empty".to_string(),
            _ => e.size.to_string(),
        };
        lines.push(format!("{:<24} {size:>7} {} {}", e.name, protection(a.protection), date(a.date, today)));
        if !a.comment.is_empty() {
            lines.push(format!(": {}", a.comment));
        }
    }
    let totals = [
        count(entries.len() - dirs, "file", "files"),
        count(dirs, "directory", "directories"),
        Some(format!("{blocks} blocks used")),
    ];
    lines.push(totals.into_iter().flatten().collect::<Vec<_>>().join(" - "));
    lines
}

/// AmigaDOS protection bits as `List` displays them, for example `----rwed`.
fn protection(p: u32) -> String {
    let flag = |bit: u32, c: char, set_means: bool| if (p >> bit & 1 != 0) == set_means { c } else { '-' };
    [
        flag(7, 'h', true),
        flag(6, 's', true),
        flag(5, 'p', true),
        flag(4, 'a', true),
        flag(3, 'r', false),
        flag(2, 'w', false),
        flag(1, 'e', false),
        flag(0, 'd', false),
    ]
    .iter()
    .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn protection_bits() {
        assert_eq!(protection(0), "----rwed");
        assert_eq!(protection(0x0F), "--------");
        assert_eq!(protection(0x45), "-s--r-e-");
    }
}

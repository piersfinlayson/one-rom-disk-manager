//! The systems that One ROM Disk Manager supports, and what `or-dm` has about each.

use std::fmt;

/// The kind of disks a system has.
#[derive(Clone, Copy, PartialEq)]
pub enum Disks {
    Amiga,
    Cbm,
    Apple,
}

pub struct System {
    /// The values of MACHINE, compared in full.
    machines: &'static [&'static str],
    /// Its name in help.
    name: &'static str,
    /// Its drives' names, as help lists them.
    drives: &'static str,
    /// Its floppy drives' names.
    floppy_drives: &'static str,
    pub disks: Disks,
    /// Its line at the end of `or-dm --help`.
    note: Option<&'static str>,
    /// The warning when a drive is slow because of too little RAM.
    pub slow_ram: Option<&'static str>,
    /// For each of `machines`, its name in the files of modules. Empty for a
    /// system without modules.
    modules: &'static [&'static str],
    /// Whether requests use the RAM that no loaded module has.
    pub shares_ram: bool,
}

const DEVICES: &str = "8 to 30";
const SLOTS: &str = "s1d1 to s7d2, the slot and drive";

static SYSTEMS: [System; 5] = [
    System {
        machines: &["Amiga"],
        name: "Amiga",
        drives: "hd0, hd1, df0, df1, df2 or df3",
        floppy_drives: "df0, df1, df2 or df3",
        disks: Disks::Amiga,
        note: Some("hd0 and hd1 are an Amiga's IDE master and slave."),
        slow_ram: None,
        modules: &[],
        shares_ram: false,
    },
    System {
        machines: &["C64"],
        name: "C64",
        drives: DEVICES,
        floppy_drives: DEVICES,
        disks: Disks::Cbm,
        note: None,
        slow_ram: None,
        modules: &["c64"],
        shares_ram: false,
    },
    System {
        machines: &["VIC-20"],
        name: "VIC-20",
        drives: DEVICES,
        floppy_drives: DEVICES,
        disks: Disks::Cbm,
        note: None,
        slow_ram: Some("Warning: Slow disk access. Use an 8K or larger RAM expansion in the VIC-20."),
        modules: &["vic20"],
        shares_ram: true,
    },
    System {
        machines: &["PET"],
        name: "PET",
        drives: "8 to 30, followed by :0 or :1 for a dual drive",
        floppy_drives: "8 to 30, followed by :0 or :1 for a dual drive",
        disks: Disks::Cbm,
        note: None,
        slow_ram: None,
        modules: &["pet"],
        shares_ram: false,
    },
    System {
        machines: &["Apple II", "Apple IIe", "Apple IIc"],
        name: "Apple II",
        drives: SLOTS,
        floppy_drives: SLOTS,
        disks: Disks::Apple,
        note: None,
        slow_ram: None,
        modules: &["apple2", "apple2e", "apple2e"],
        shares_ram: false,
    },
];

/// MACHINE, the name the Disk Manager ROM has for its system. It can be displayed, and
/// what `or-dm` has about the system is in its row.
#[derive(Clone)]
pub struct Machine(String);

impl Machine {
    /// From MACHINE's bytes in the response to HELLO.
    pub fn new(name: &[u8]) -> Self {
        Self(String::from_utf8_lossy(name).trim_end().to_string())
    }

    /// Its system's row. None for a system that `or-dm` doesn't have.
    pub fn system(&self) -> Option<&'static System> {
        SYSTEMS.iter().find(|s| s.machines.contains(&self.0.as_str()))
    }

    pub fn disks(&self) -> Option<Disks> {
        self.system().map(|s| s.disks)
    }

    /// Its name in the files of modules.
    pub fn modules(&self) -> Option<&'static str> {
        let s = self.system()?;
        let n = s.machines.iter().position(|m| *m == self.0)?;
        s.modules.get(n).copied()
    }
}

/// Before HELLO has identified the system.
impl Default for Machine {
    fn default() -> Self {
        Self("system".into())
    }
}

impl fmt::Display for Machine {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// The drives a command can use.
#[derive(Clone, Copy)]
pub enum Command {
    Any,
    Floppy,
    /// Only for an Amiga's disks.
    Mount,
    /// Only for CBM DOS disks.
    Validate,
}

/// The table of drives at the end of a command's help. Systems with the same drives
/// share a line.
pub fn drives_help(command: Command) -> String {
    let mut lines: Vec<(String, &str)> = Vec::new();
    for system in &SYSTEMS {
        let used = match command {
            Command::Any | Command::Floppy => true,
            Command::Mount => system.disks == Disks::Amiga,
            Command::Validate => system.disks == Disks::Cbm,
        };
        if !used {
            continue;
        }
        let drives = if matches!(command, Command::Floppy) { system.floppy_drives } else { system.drives };
        match lines.iter_mut().find(|(_, d)| *d == drives) {
            Some((names, _)) => *names = format!("{names} and {}", system.name),
            None => lines.push((system.name.to_string(), drives)),
        }
    }
    let width = lines.iter().map(|(names, _)| names.len()).max().unwrap_or(0);
    let lines = lines.iter().map(|(names, drives)| format!("\n  {names:width$}  {drives}"));
    format!("Drives:{}", lines.collect::<String>())
}

/// The systems' lines at the end of `or-dm --help`.
pub fn notes() -> impl Iterator<Item = &'static str> {
    SYSTEMS.iter().filter_map(|s| s.note)
}

/// The names of every system, as MACHINE and help have them.
#[cfg(test)]
pub fn names() -> impl Iterator<Item = &'static str> {
    let mut names: Vec<&str> = SYSTEMS.iter().flat_map(|s| s.machines.iter().copied().chain([s.name])).collect();
    names.sort();
    names.dedup();
    names.into_iter()
}

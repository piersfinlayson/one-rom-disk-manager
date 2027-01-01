//! The options that only some disks support. Each DOS has its own, with its other parts, and
//! the commands add them to their arguments.

use std::any::Any;
use std::marker::PhantomData;

use clap::builder::{PossibleValuesParser, TypedValueParser};
use clap::parser::ValueSource;
use clap::{Arg, ArgMatches, Args, FromArgMatches};

use super::{Dos, Help, all, help, list};

/// The commands that have some.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Command {
    Get,
    Put,
    Mkdir,
    Type,
    /// `format`, for the volume and for a hard disk.
    Format,
    FormatHardDisk,
    TestFloppy,
}

pub struct Opt {
    pub arg: Arg,
    /// Whether the error for more than one option with the wrong disk is about this one,
    /// and not one that is before it in help.
    pub first: bool,
}

impl Opt {
    pub fn new(arg: Arg) -> Self {
        Self { arg, first: false }
    }
}

/// Each DOS's options of `command`. One that two of them have is the first's.
fn of(command: Command) -> Vec<Vec<Opt>> {
    let mut known: Vec<String> = Vec::new();
    let mut new = |o: &Opt| {
        let id = o.arg.get_id().to_string();
        let new = !known.contains(&id);
        known.push(id);
        new
    };
    all().map(|d| d.options(command).into_iter().filter(&mut new).collect()).collect()
}

/// The options of `command` that a user typed.
#[derive(Clone, Debug)]
pub struct Typed {
    command: Command,
    matches: ArgMatches,
}

impl Typed {
    /// No options, for a file that a command isn't about by itself.
    pub fn none(command: Command) -> Self {
        Self { command, matches: ArgMatches::default() }
    }

    fn is_typed(&self, id: &str) -> bool {
        self.matches.try_contains_id(id).is_ok_and(|c| c) && self.matches.value_source(id) == Some(ValueSource::CommandLine)
    }

    pub fn has(&self, id: &str) -> bool {
        self.is_typed(id)
    }

    pub fn value<T: Any + Clone + Send + Sync>(&self, id: &str) -> Option<&T> {
        self.matches.try_get_one(id).ok().flatten()
    }

    /// The option an error is about when the disk doesn't support it.
    pub fn first(&self) -> Option<String> {
        of(self.command).into_iter().rev().find_map(|mut options| {
            options.sort_by_key(|o| !o.first);
            options.into_iter().find(|o| self.is_typed(o.arg.get_id().as_str())).map(|o| o.arg.get_id().to_string())
        })
    }

    /// Fails for an option that the disks of `dos` don't have.
    pub fn check(&self, dos: Option<&dyn Dos>) -> Result<(), String> {
        let Some(id) = self.first() else { return Ok(()) };
        if dos.is_some_and(|d| has_option(d, self.command, &id)) {
            return Ok(());
        }
        Err(format!("--{} requires {}", id.replace('_', "-"), disks_with(self.command, &id)))
    }
}

fn has_option(dos: &dyn Dos, command: Command, id: &str) -> bool {
    dos.options(command).iter().any(|o| o.arg.get_id() == id)
}

/// The disks that support an option, for example `a CBM DOS or Apple II disk`.
fn disks_with(command: Command, id: &str) -> String {
    disks_of(all().filter(|&d| has_option(d, command, id)))
}

/// The disks of each of `dos`, as one phrase.
fn disks_of(dos: impl Iterator<Item = &'static dyn Dos>) -> String {
    let names: Vec<String> = dos
        .enumerate()
        .map(|(i, d)| {
            let name = d.disks().trim_end_matches(" disk");
            let bare = name.strip_prefix("a ").or_else(|| name.strip_prefix("an ")).unwrap_or(name);
            if i == 0 { name } else { bare }.to_string()
        })
        .collect();
    format!("{} disk", list(&names))
}

/// The help of `--fs`.
pub fn fs_help() -> String {
    let disks = disks_of(all().filter(|d| !d.values().is_empty()));
    let notes: String = help(Help::Fs).iter().map(|note| format!(" {note}")).collect();
    let defaults = help(Help::FsDefault).join(", or ");
    format!("Filesystem of {disks}.{notes} [default: {defaults}]")
}

/// A command with options of its own for some disks.
pub trait Has {
    const COMMAND: Command;
}

macro_rules! commands {
    ($($name:ident,)*) => {
        $(
            pub struct $name;

            impl Has for $name {
                const COMMAND: Command = Command::$name;
            }
        )*
    };
}

commands! {
    Get,
    Put,
    Mkdir,
    Type,
    Format,
    FormatHardDisk,
    TestFloppy,
}

/// The arguments of command `C` that the DOSes add.
pub struct Own<C>(Typed, PhantomData<C>);

impl<C: Has> Default for Own<C> {
    fn default() -> Self {
        Self(Typed::none(C::COMMAND), PhantomData)
    }
}

impl<C> std::ops::Deref for Own<C> {
    type Target = Typed;

    fn deref(&self) -> &Typed {
        &self.0
    }
}

impl<C: Has> Args for Own<C> {
    fn augment_args(command: clap::Command) -> clap::Command {
        of(C::COMMAND).into_iter().flatten().fold(command, |c, o| c.arg(o.arg))
    }

    fn augment_args_for_update(command: clap::Command) -> clap::Command {
        Self::augment_args(command)
    }
}

impl<C: Has> FromArgMatches for Own<C> {
    fn from_arg_matches(m: &ArgMatches) -> Result<Self, clap::Error> {
        Ok(Self(Typed { command: C::COMMAND, matches: m.clone() }, PhantomData))
    }

    fn update_from_arg_matches(&mut self, m: &ArgMatches) -> Result<(), clap::Error> {
        *self = Self::from_arg_matches(m)?;
        Ok(())
    }
}

/// A value of `--fs`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Fs(pub &'static str);

impl Fs {
    pub fn dos(self) -> &'static dyn Dos {
        all().find(|d| d.values().contains(&self)).expect("a DOS has the value")
    }

    pub fn parser() -> impl TypedValueParser<Value = Fs> {
        let values = || all().flat_map(|d| d.values().iter().copied());
        let possible: Vec<&str> = values().map(|fs| fs.0).collect();
        PossibleValuesParser::new(possible).map(move |s| values().find(|v| v.0 == s).expect("a value"))
    }

    /// Fails for a value that isn't for the disks of `dos`.
    pub fn check(value: Option<Fs>, dos: &dyn Dos) -> Result<(), String> {
        match value {
            Some(v) if !dos.values().contains(&v) => Err(v.dos().wrong_value(v, dos)),
            _ => Ok(()),
        }
    }
}

/// Fails for `--id` with a disk whose DOS doesn't have it.
pub fn check_id(id: Option<&str>, dos: &dyn Dos) -> Result<(), String> {
    match id {
        Some(_) if !has_option(dos, Command::Format, "id") => Err(format!("--id requires {}", disks_with(Command::Format, "id"))),
        _ => Ok(()),
    }
}

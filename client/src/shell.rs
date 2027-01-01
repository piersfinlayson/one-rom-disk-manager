//! The interactive session: file commands at a prompt, with `cd` for the
//! disk's directory and `lcd` and `lls` for the PC directory.

use std::path::PathBuf;

use clap::{Parser, Subcommand};
use rustyline::error::ReadlineError;

use crate::files::{FileCommand, Session, first_help, size};
use crate::fs::{self, Example, In};
use crate::pipe::{self, Reason};
use crate::stop;

#[derive(Parser)]
#[command(no_binary_name = true, name = "", disable_version_flag = true)]
struct Line {
    #[command(subcommand)]
    command: ShellCommand,
}

#[cfg(test)]
pub(crate) fn command() -> clap::Command {
    <Line as clap::CommandFactory>::command()
}

#[derive(Subcommand)]
enum ShellCommand {
    #[command(flatten)]
    File(FileCommand),
    /// Display or change the directory on the disk
    #[command(after_help = first_help(In::Shell))]
    Cd {
        #[arg(help = fs::example("Path on the disk, for example {}", Example::NewDirectory, &["Test", "/"]))]
        path: Option<String>,
    },
    /// Display or change the PC directory used by get and put
    Lcd {
        /// PC directory
        path: Option<PathBuf>,
    },
    /// List a PC directory
    Lls {
        /// PC directory [default: the current directory]
        path: Option<PathBuf>,
    },
    /// End the session
    #[command(alias = "quit")]
    Exit,
}

/// Splits a line at spaces. Double quotes enclose a word containing spaces.
fn words(line: &str) -> Result<Vec<String>, String> {
    let mut out = Vec::new();
    let mut word: Option<String> = None;
    let mut quoted = false;
    for c in line.chars() {
        match c {
            '"' => {
                quoted = !quoted;
                word.get_or_insert_default();
            }
            c if c.is_whitespace() && !quoted => out.extend(word.take()),
            c => word.get_or_insert_default().push(c),
        }
    }
    if quoted {
        return Err("a quote isn't closed".into());
    }
    out.extend(word);
    Ok(out)
}

fn lcd(path: Option<PathBuf>) -> Result<(), String> {
    match path {
        Some(p) => std::env::set_current_dir(&p).map_err(|e| format!("{}: {}", p.display(), crate::text::os(&e))),
        None => {
            let d = std::env::current_dir().map_err(|e| e.to_string())?;
            println!("{}", d.display());
            Ok(())
        }
    }
}

fn lls(path: Option<PathBuf>) -> Result<(), String> {
    let dir = path.unwrap_or_else(|| PathBuf::from("."));
    let mut entries: Vec<_> = std::fs::read_dir(&dir)
        .and_then(|d| d.collect::<std::io::Result<Vec<_>>>())
        .map_err(|e| format!("{}: {}", dir.display(), crate::text::os(&e)))?;
    entries.sort_by_key(|e| e.file_name());
    for e in entries {
        let kind = match e.metadata() {
            Ok(m) if m.is_dir() => "Dir".to_string(),
            Ok(m) => size(m.len()),
            Err(_) => "?".to_string(),
        };
        println!("{:<30} {kind:>10}", e.file_name().to_string_lossy());
    }
    Ok(())
}

/// `why` a session ended, or nothing when the error `shown` started with it.
fn not_shown(why: String, shown: &str) -> String {
    match why.lines().next() == shown.lines().next() {
        true => String::new(),
        false => why,
    }
}

/// Runs commands until `exit` or Ctrl-D. Fails if the disk can no longer be
/// used.
pub fn run(session: &mut Session) -> Result<(), String> {
    session.start_at_first_volume();
    loop {
        let prompt = session.prompt();
        let line = match session.editor()?.readline(&prompt) {
            Ok(l) => l,
            Err(ReadlineError::Interrupted) => continue,
            Err(ReadlineError::Eof) => return Ok(()),
            Err(e) => return Err(e.to_string()),
        };
        let words = match words(&line) {
            Ok(w) if w.is_empty() => continue,
            Ok(w) => w,
            Err(e) => {
                eprintln!("{e}");
                continue;
            }
        };
        let _ = session.editor()?.add_history_entry(line.as_str());
        let command = match Line::try_parse_from(&words) {
            Ok(l) => l.command,
            Err(e) => {
                let _ = e.print();
                continue;
            }
        };
        stop::clear();
        let refreshed = match command {
            ShellCommand::File(_) | ShellCommand::Cd { .. } => session.refresh(),
            _ => Ok(()),
        };
        let exit = matches!(command, ShellCommand::Exit);
        let r = refreshed.and_then(|()| match command {
            ShellCommand::Exit => Ok(()),
            ShellCommand::Cd { path } => session.cd(path.as_deref()),
            ShellCommand::Lcd { path } => lcd(path),
            ShellCommand::Lls { path } => lls(path),
            ShellCommand::File(c) => session.run(&c),
        });
        if exit {
            return Ok(());
        }
        let shown = r.err().unwrap_or_default();
        if !shown.is_empty() {
            eprintln!("{shown}");
        }
        if session.disk().has_ended() {
            let why = session.disk().wait_ended();
            pipe::bye(Reason::Error, &why);
            return Err(not_shown(why, &shown));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splits_words_with_quotes() {
        assert_eq!(words(" get  DH0:a  b ").unwrap(), ["get", "DH0:a", "b"]);
        assert_eq!(words(r#"put "My File" "Work:A B""#).unwrap(), ["put", "My File", "Work:A B"]);
        assert_eq!(words(r#"ls """#).unwrap(), ["ls", ""]);
        assert!(words(r#"ls "x"#).is_err());
    }

    /// Y135.
    #[test]
    fn the_end_of_a_session_is_displayed_once() {
        let why = || "The C64 stopped responding.\nReset the C64.".to_string();
        assert_eq!(not_shown(why(), &why()), "");
        assert_eq!(not_shown(why(), "The C64 stopped responding.\nDrive 8 partially written.\nReset the C64."), "");
        assert_eq!(not_shown(why(), ""), why());
        assert_eq!(not_shown(why(), "8: disk full"), why());
    }
}

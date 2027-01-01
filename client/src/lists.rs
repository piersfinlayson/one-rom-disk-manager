//! Fails for a system, drive, image format or ROM type that is typed outside its
//! table, in a string of the source or in the help of a command.
//!
//! `lists.txt` has what is there outside them: the file or command, the word and
//! how often. A line that no longer fits fails too.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use onerom_config::chip::CHIP_TYPES;

use crate::system::Command;
use crate::{drive, image, system};

/// The files of the tables. A name that ends in `/` is every file below it.
const TABLES: [&str; 9] = ["system.rs", "modules.rs", "drive.rs", "image.rs", "layout/", "fs/mod.rs", "fs/apple/", "fs/cbm/", "fs/ffs/"];

/// The systems, the drives and the other words in `text`, once for each time they are
/// there.
fn words(text: &str) -> (Vec<String>, Vec<String>) {
    // The Amiga's row is a system, and the last rows are descriptions.
    let drives = drive::DRIVES.iter().filter(|d| !d.blocks && d.names != ["Amiga"]);
    let mut listed: Vec<String> = drives.flat_map(|d| d.names.iter().chain(d.in_model)).map(|d| d.to_string()).collect();
    listed.extend((0..4).flat_map(|n| [format!("df{n}"), format!("DF{n}")]));
    listed.extend((0..2).flat_map(|n| [format!("hd{n}"), format!("HD{n}")]));
    listed.extend((1..8).flat_map(|s| [1, 2].map(|d| format!("s{s}d{d}"))));
    for (extension, name) in image::names() {
        listed.push(format!(".{extension}"));
        listed.push(name.to_string());
    }
    listed.extend(CHIP_TYPES.iter().map(|c| c.name().to_string()));
    listed.sort();
    listed.dedup();

    let systems = system::names().flat_map(|s| found(text, s)).collect();
    let mut others: Vec<String> = listed.iter().flat_map(|w| found(text, w)).collect();
    // An extension by itself.
    others.extend(image::names().filter(|(e, _)| *e == text).map(|(e, _)| e.to_string()));
    (systems, others)
}

/// `word` once for each time it is in `text` and isn't part of a longer word.
fn found(text: &str, word: &str) -> Vec<String> {
    let joins = |c: Option<char>| c.is_some_and(|c| c.is_ascii_alphanumeric() || c == '_');
    text.match_indices(word)
        .filter(|(at, _)| (word.starts_with('.') || !joins(text[..*at].chars().next_back())) && !joins(text[at + word.len()..].chars().next()))
        .map(|_| word.to_string())
        .collect()
}

enum Token {
    Text(String, usize),
    Word(String),
    Mark(char),
}

/// The strings, words and punctuation of Rust source, without its comments.
fn tokens(source: &str) -> Vec<Token> {
    let c: Vec<char> = source.chars().collect();
    let at = |i: usize| c.get(i).copied().unwrap_or('\0');
    let (mut out, mut i, mut line) = (Vec::new(), 0, 1);
    while i < c.len() {
        let start = i;
        if at(i) == '/' && at(i + 1) == '/' {
            while i < c.len() && at(i) != '\n' {
                i += 1;
            }
        } else if at(i) == '/' && at(i + 1) == '*' {
            let mut depth = 0;
            loop {
                match (at(i), at(i + 1)) {
                    ('/', '*') => (depth, i) = (depth + 1, i + 2),
                    ('*', '/') => (depth, i) = (depth - 1, i + 2),
                    _ => i += 1,
                }
                if depth == 0 || i >= c.len() {
                    break;
                }
            }
        } else if at(i) == '"' || (at(i) == 'r' && matches!(at(i + 1), '"' | '#')) {
            let raw = at(i) == 'r';
            i += usize::from(raw);
            let hashes = (i..).take_while(|&j| at(j) == '#').count();
            i += hashes + 1;
            let mut text = String::new();
            while i < c.len() && !(at(i) == '"' && (1..=hashes).all(|n| at(i + n) == '#')) {
                if at(i) == '\\' && !raw {
                    text.push(' ');
                    i += 2;
                } else {
                    text.push(at(i));
                    i += 1;
                }
            }
            i += hashes + 1;
            out.push(Token::Text(text, line));
        } else if at(i) == '\'' && (at(i + 1) == '\\' || at(i + 2) == '\'') {
            i += 2 + usize::from(at(i + 1) == '\\');
            while i < c.len() && at(i) != '\'' {
                i += 1;
            }
            i += 1;
        } else if at(i).is_alphanumeric() || at(i) == '_' {
            while at(i).is_alphanumeric() || at(i) == '_' {
                i += 1;
            }
            out.push(Token::Word(c[start..i].iter().collect()));
        } else {
            if !at(i).is_whitespace() {
                out.push(Token::Mark(at(i)));
            }
            i += 1;
        }
        line += c[start..i.min(c.len())].iter().filter(|&&c| c == '\n').count();
    }
    out
}

/// The strings of the source that aren't a test's, each with its line.
fn strings(source: &str) -> Vec<(String, usize)> {
    let tokens = tokens(source);
    let (mut out, mut i) = (Vec::new(), 0);
    while i < tokens.len() {
        if let (Token::Mark('#'), Some(Token::Mark('['))) = (&tokens[i], tokens.get(i + 1)) {
            let end = closing(&tokens, i + 1);
            let has = |w: &str| tokens[i..end].iter().any(|t| matches!(t, Token::Word(x) if x == w));
            if has("test") && !has("not") {
                i = end + 1;
                // To the end of the item: its body, or the `;`.
                while i < tokens.len() {
                    match tokens[i] {
                        Token::Mark(';') => break,
                        Token::Mark('{') => {
                            i = closing(&tokens, i);
                            break;
                        }
                        Token::Mark('(' | '[') => i = closing(&tokens, i),
                        _ => {}
                    }
                    i += 1;
                }
                i += 1;
                continue;
            }
        }
        if let Token::Text(text, line) = &tokens[i] {
            out.push((text.clone(), *line));
        }
        i += 1;
    }
    out
}

/// The index of the mark that closes the one at `open`.
fn closing(tokens: &[Token], open: usize) -> usize {
    let mut depth = 0;
    for (i, token) in tokens.iter().enumerate().skip(open) {
        match token {
            Token::Mark('(' | '[' | '{') => depth += 1,
            Token::Mark(')' | ']' | '}') => depth -= 1,
            _ => continue,
        }
        if depth == 0 {
            return i;
        }
    }
    tokens.len()
}

fn sources(dir: &Path, out: &mut Vec<PathBuf>) {
    for entry in std::fs::read_dir(dir).expect("a folder of the source") {
        let path = entry.expect("an entry").path();
        if path.is_dir() {
            sources(&path, out);
        } else if path.extension().is_some_and(|e| e == "rs") {
            out.push(path);
        }
    }
}

/// Each word found, by where it is and the word, with the lines it is on.
type Found = BTreeMap<(String, String), Vec<usize>>;

fn in_source() -> Found {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let mut files = Vec::new();
    sources(&root.join("src"), &mut files);
    sources(&root.join("examples"), &mut files);
    let mut out = Found::new();
    for file in files {
        let name = file.strip_prefix(root).expect("below the root").to_string_lossy().replace('\\', "/");
        let name = name.strip_prefix("src/").unwrap_or(&name);
        let stem = file.file_stem().and_then(|s| s.to_str()).expect("a name");
        let table = TABLES.iter().any(|t| name == *t || (t.ends_with('/') && name.starts_with(t)));
        if table || stem == "lists" || stem == "tests" || stem.ends_with("_tests") {
            continue;
        }
        for (text, line) in strings(&std::fs::read_to_string(&file).expect("a source file")) {
            let (systems, others) = words(&text);
            for word in systems.into_iter().chain(others) {
                out.entry((name.to_string(), word)).or_default().push(line);
            }
        }
    }
    out
}

/// A system by itself in a line of help is allowed. A list of them isn't.
fn in_help_of(command: &mut clap::Command, name: &str, out: &mut Found) {
    // What is built from the tables isn't typed.
    let mut help = command.render_long_help().to_string();
    for built in [Command::Any, Command::Floppy, Command::Mount, Command::Validate].map(system::drives_help) {
        help = help.replace(&built, "");
    }
    for built in [image::extensions_help(), image::created_help(), drive::single_sided_help("Format"), drive::single_sided_help("Test and format"), crate::fs::cbm::after_star_help(), crate::fs::list(&crate::fs::help(crate::fs::Help::Image)), crate::fs::options::fs_help(), crate::fs::about("mount").to_string()] {
        help = help.replace(&built, "");
    }
    for note in system::notes() {
        help = help.replace(note, "");
    }
    for (number, line) in help.lines().enumerate() {
        let (systems, others) = words(line);
        let list = systems.len() > 1;
        for word in systems.into_iter().filter(|_| list).chain(others) {
            out.entry((name.to_string(), word)).or_default().push(number + 1);
        }
    }
    for sub in command.get_subcommands_mut().filter(|c| c.get_name() != "help") {
        let name = format!("{name} {}", sub.get_name()).trim_start().to_string();
        in_help_of(sub, &name, out);
    }
}

fn in_help() -> Found {
    let mut out = Found::new();
    for (name, mut command) in [("or-dm", crate::command()), ("shell:", crate::shell::command())] {
        command.build();
        in_help_of(&mut command, name, &mut out);
    }
    out
}

#[test]
fn systems_drives_formats_and_rom_types_are_only_in_their_tables() {
    let mut found = in_source();
    found.extend(in_help().into_iter().map(|((name, word), lines)| ((format!("help: {name}"), word), lines)));
    let allowed: BTreeMap<(String, String), usize> = include_str!("lists.txt")
        .lines()
        .map(|l| {
            let mut fields = l.split('\t');
            let mut field = || fields.next().expect("place, word and count");
            ((field().to_string(), field().to_string()), field().parse().expect("a count"))
        })
        .collect();
    let mut wrong = Vec::new();
    for (key, lines) in &found {
        let may = allowed.get(key).copied().unwrap_or(0);
        if lines.len() > may {
            wrong.push(format!("{}: {} is typed {} times and {may} are allowed. Lines {lines:?}", key.0, key.1, lines.len()));
        }
    }
    for (key, &may) in &allowed {
        let is = found.get(key).map_or(0, Vec::len);
        if is < may {
            wrong.push(format!("{}: {} is typed {is} times. Change its {may} in lists.txt", key.0, key.1));
        }
    }
    let now: String = found.iter().map(|((place, word), lines)| format!("{place}\t{word}\t{}\n", lines.len())).collect();
    let file = std::env::temp_dir().join("or-dm-lists.txt");
    std::fs::write(&file, now).expect("a file in the temporary folder");
    assert!(wrong.is_empty(), "{}\nWhat is typed now is in {}", wrong.join("\n"), file.display());
}

#[test]
fn comments_and_tests_are_not_read() {
    let source = r##"
        // "Amiga"
        /* "C64" /* "C64" */ */
        #[cfg(test)]
        mod a { fn f() { let x = ("PET", '"', "}"); } }
        #[cfg(all(test, unix))]
        mod b;
        fn g<'a>(c: char) -> &'a str { if c == '"' { r#"a "1541" b"# } else { "one\ntwo" } }
    "##;
    let texts: Vec<String> = strings(source).into_iter().map(|(t, _)| t).collect();
    assert_eq!(texts, ["a \"1541\" b", "one two"]);
    assert_eq!(words("Apple IIe, a 1541 and x1541x.d64").1, [".d64", "1541"]);
}

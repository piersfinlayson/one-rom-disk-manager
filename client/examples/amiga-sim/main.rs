//! Simulates the Disk Manager ROM of PROTOCOL.md on a pseudo-terminal.

#[cfg(unix)]
mod cli;
#[cfg(unix)]
#[allow(dead_code)]
#[path = "../../src/codes.rs"]
mod codes;
// The client's tests use the parts of the simulator this program doesn't.
#[cfg(unix)]
#[allow(dead_code)]
mod sim;

#[cfg(unix)]
fn main() -> std::process::ExitCode {
    cli::main()
}

#[cfg(not(unix))]
fn main() -> std::process::ExitCode {
    eprintln!("amiga-sim: not supported on Windows");
    std::process::ExitCode::FAILURE
}

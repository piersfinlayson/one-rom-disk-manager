//! Ctrl-C while a file command runs. The command stops at the next point where
//! stopping leaves the volume valid.

use std::io;
use std::sync::atomic::{AtomicBool, Ordering};

static REQUESTED: AtomicBool = AtomicBool::new(false);

/// Makes Ctrl-C set the flag instead of ending the process.
pub fn install() -> Result<(), String> {
    match ctrlc::set_handler(|| REQUESTED.store(true, Ordering::SeqCst)) {
        // The tests run more than one command in a process.
        Err(ctrlc::Error::MultipleHandlers) => Ok(()),
        r => r.map_err(|e| e.to_string()),
    }
}

/// The same as Ctrl-C.
#[cfg(all(test, unix))]
pub fn request() {
    REQUESTED.store(true, Ordering::SeqCst);
}

pub fn clear() {
    REQUESTED.store(false, Ordering::SeqCst);
}

/// Whether Ctrl-C has been pressed since the last `clear`.
pub fn requested() -> bool {
    REQUESTED.load(Ordering::SeqCst)
}

/// Fails with `Interrupted` once Ctrl-C has been pressed.
pub fn check() -> io::Result<()> {
    if REQUESTED.load(Ordering::SeqCst) {
        Err(io::Error::new(io::ErrorKind::Interrupted, "stopped"))
    } else {
        Ok(())
    }
}

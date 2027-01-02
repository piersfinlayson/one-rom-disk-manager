//! Time for the tests of the client and the simulator.
//!
//! `pair` joins the client and the simulator and starts a clock. The clock moves only when
//! every thread on it is waiting, and then to the end of the first wait. How fast the
//! computer is doesn't change a test's result, and a wait takes no time.
//!
//! On a thread without a clock everything here is the standard library's.

use std::cell::RefCell;
use std::collections::{BTreeMap, VecDeque};
use std::io::{self, Read, Write};
use std::ops::{Add, Deref, DerefMut, Sub};
use std::sync::{Arc, Condvar, TryLockError};
use std::time::Duration;

use serialport::{ClearBuffer, DataBits, FlowControl, Parity, SerialPort, StopBits};

/// The bytes on their way to each end of a pair of ports, and whether each end is open.
#[derive(Default)]
struct Wire {
    to: [VecDeque<u8>; 2],
    closed: [bool; 2],
}

struct State {
    now: std::time::Instant,
    threads: usize,
    /// The threads that are waiting, and until when.
    waiting: BTreeMap<u64, Option<std::time::Instant>>,
    next: u64,
    /// Goes up whenever something a thread can wait for changes.
    changes: u64,
    wires: Vec<Wire>,
}

struct Clock {
    state: std::sync::Mutex<State>,
    changed: Condvar,
}

impl Clock {
    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap()
    }

    fn change(&self, s: &mut State) {
        s.changes += 1;
        s.waiting.clear();
        self.changed.notify_all();
    }

    /// Moves the time if every thread is waiting.
    fn advance(&self, s: &mut State) {
        if s.threads == 0 || s.waiting.len() < s.threads {
            return;
        }
        if let Some(first) = s.waiting.values().flatten().min() {
            s.now = s.now.max(*first);
            self.change(s);
        } else {
            // Nothing can end these waits.
            eprintln!("every thread on the test's clock waits for another");
            std::process::abort();
        }
    }

    /// Waits until `done` returns something, or until `end`.
    fn wait<T>(&self, end: Option<std::time::Instant>, mut done: impl FnMut(&mut State) -> Option<T>) -> Option<T> {
        let mut s = self.state();
        loop {
            if let Some(t) = done(&mut s) {
                return Some(t);
            }
            if end.is_some_and(|end| s.now >= end) {
                return None;
            }
            s.next += 1;
            let (id, changes) = (s.next, s.changes);
            s.waiting.insert(id, end);
            self.advance(&mut s);
            while s.changes == changes {
                s = self.changed.wait(s).unwrap();
            }
        }
    }
}

/// A thread's place on a clock.
struct Member(Arc<Clock>);

impl Member {
    fn new(clock: &Arc<Clock>) -> Self {
        clock.state().threads += 1;
        Self(clock.clone())
    }
}

impl Drop for Member {
    fn drop(&mut self) {
        let mut s = self.0.state();
        s.threads -= 1;
        self.0.advance(&mut s);
    }
}

thread_local!(static MEMBER: RefCell<Option<Member>> = const { RefCell::new(None) });

/// This thread's clock.
fn clock() -> Option<Arc<Clock>> {
    MEMBER.try_with(|m| m.borrow().as_ref().map(|m| m.0.clone())).ok().flatten()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Instant(std::time::Instant);

impl Instant {
    pub fn now() -> Self {
        Self(clock().map_or_else(std::time::Instant::now, |c| c.state().now))
    }

    pub fn elapsed(&self) -> Duration {
        Self::now().saturating_duration_since(*self)
    }

    pub fn saturating_duration_since(&self, earlier: Self) -> Duration {
        self.0.saturating_duration_since(earlier.0)
    }

    pub fn checked_duration_since(&self, earlier: Self) -> Option<Duration> {
        self.0.checked_duration_since(earlier.0)
    }
}

impl Add<Duration> for Instant {
    type Output = Self;
    fn add(self, d: Duration) -> Self {
        Self(self.0 + d)
    }
}

impl Sub for Instant {
    type Output = Duration;
    fn sub(self, earlier: Self) -> Duration {
        self.0 - earlier.0
    }
}

pub mod thread {
    pub use std::thread::*;
    use super::*;

    pub fn sleep(d: Duration) {
        match clock() {
            Some(c) => {
                let end = c.state().now + d;
                c.wait(Some(end), |_| None::<()>);
            }
            None => std::thread::sleep(d),
        }
    }

    /// The new thread is on this thread's clock.
    pub fn spawn<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> JoinHandle<T> {
        let member = clock().map(|c| Member::new(&c));
        std::thread::spawn(move || {
            MEMBER.set(member);
            f()
        })
    }
}

/// A mutex whose owner can wait on the clock while it has the lock.
#[derive(Default)]
pub struct Mutex<T>(std::sync::Mutex<T>);

pub struct Guard<'a, T>(Option<std::sync::MutexGuard<'a, T>>);

impl<T> Mutex<T> {
    pub const fn new(t: T) -> Self {
        Self(std::sync::Mutex::new(t))
    }

    pub fn lock(&self) -> std::sync::LockResult<Guard<'_, T>> {
        let lock = match clock() {
            None => self.0.lock().map_err(|e| e.into_inner()),
            Some(c) => c
                .wait(None, |_| match self.0.try_lock() {
                    Ok(g) => Some(Ok(g)),
                    Err(TryLockError::Poisoned(e)) => Some(Err(e.into_inner())),
                    Err(TryLockError::WouldBlock) => None,
                })
                .expect("a wait without an end"),
        };
        match lock {
            Ok(g) => Ok(Guard(Some(g))),
            Err(g) => Err(std::sync::PoisonError::new(Guard(Some(g)))),
        }
    }
}

impl<T> Deref for Guard<'_, T> {
    type Target = T;
    fn deref(&self) -> &T {
        self.0.as_ref().unwrap()
    }
}

impl<T> DerefMut for Guard<'_, T> {
    fn deref_mut(&mut self) -> &mut T {
        self.0.as_mut().unwrap()
    }
}

impl<T> Drop for Guard<'_, T> {
    fn drop(&mut self) {
        self.0 = None;
        if let Some(c) = clock() {
            c.change(&mut c.state());
        }
    }
}

/// One end of a pair. It is closed when its last clone is dropped.
struct End {
    clock: Arc<Clock>,
    wire: usize,
    side: usize,
}

impl Drop for End {
    fn drop(&mut self) {
        let mut s = self.clock.state();
        s.wires[self.wire].closed[self.side] = true;
        self.clock.change(&mut s);
    }
}

pub struct Port {
    end: Arc<End>,
    timeout: Duration,
}

/// Two ports that are joined. This thread is on their clock until it ends.
pub fn pair() -> (Port, Port) {
    let clock = clock().unwrap_or_else(|| {
        let state = State {
            now: std::time::Instant::now(),
            threads: 0,
            waiting: BTreeMap::new(),
            next: 0,
            changes: 0,
            wires: Vec::new(),
        };
        let clock = Arc::new(Clock { state: std::sync::Mutex::new(state), changed: Condvar::new() });
        MEMBER.set(Some(Member::new(&clock)));
        clock
    });
    let wire = {
        let mut s = clock.state();
        s.wires.push(Wire::default());
        s.wires.len() - 1
    };
    let end = |side| Port { end: Arc::new(End { clock: clock.clone(), wire, side }), timeout: Duration::ZERO };
    (end(0), end(1))
}

impl Read for Port {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let End { clock, wire, side } = &*self.end;
        let until = clock.state().now + self.timeout;
        let read = clock.wait(Some(until), |s| {
            let w = &mut s.wires[*wire];
            if w.to[*side].is_empty() {
                return w.closed[1 - side].then(|| Err(io::ErrorKind::BrokenPipe.into()));
            }
            Some(w.to[*side].read(buf))
        });
        if matches!(read, Some(Ok(_))) {
            clock.change(&mut clock.state());
        }
        read.unwrap_or(Err(io::ErrorKind::TimedOut.into()))
    }
}

impl Write for Port {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let End { clock, wire, side } = &*self.end;
        let mut s = clock.state();
        let w = &mut s.wires[*wire];
        if w.closed[1 - side] {
            return Err(io::ErrorKind::BrokenPipe.into());
        }
        w.to[1 - side].extend(buf);
        clock.change(&mut s);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// What the client and the simulator don't use.
fn unused<T>() -> serialport::Result<T> {
    unimplemented!("not in the tests' port")
}

impl SerialPort for Port {
    fn timeout(&self) -> Duration {
        self.timeout
    }
    fn set_timeout(&mut self, timeout: Duration) -> serialport::Result<()> {
        self.timeout = timeout;
        Ok(())
    }
    fn bytes_to_read(&self) -> serialport::Result<u32> {
        Ok(self.end.clock.state().wires[self.end.wire].to[self.end.side].len() as u32)
    }
    fn bytes_to_write(&self) -> serialport::Result<u32> {
        Ok(self.end.clock.state().wires[self.end.wire].to[1 - self.end.side].len() as u32)
    }
    fn try_clone(&self) -> serialport::Result<Box<dyn SerialPort>> {
        Ok(Box::new(Port { end: self.end.clone(), timeout: self.timeout }))
    }

    fn name(&self) -> Option<String> {
        None
    }
    fn baud_rate(&self) -> serialport::Result<u32> {
        unused()
    }
    fn data_bits(&self) -> serialport::Result<DataBits> {
        unused()
    }
    fn flow_control(&self) -> serialport::Result<FlowControl> {
        unused()
    }
    fn parity(&self) -> serialport::Result<Parity> {
        unused()
    }
    fn stop_bits(&self) -> serialport::Result<StopBits> {
        unused()
    }
    fn set_baud_rate(&mut self, _: u32) -> serialport::Result<()> {
        unused()
    }
    fn set_data_bits(&mut self, _: DataBits) -> serialport::Result<()> {
        unused()
    }
    fn set_flow_control(&mut self, _: FlowControl) -> serialport::Result<()> {
        unused()
    }
    fn set_parity(&mut self, _: Parity) -> serialport::Result<()> {
        unused()
    }
    fn set_stop_bits(&mut self, _: StopBits) -> serialport::Result<()> {
        unused()
    }
    fn write_request_to_send(&mut self, _: bool) -> serialport::Result<()> {
        unused()
    }
    fn write_data_terminal_ready(&mut self, _: bool) -> serialport::Result<()> {
        unused()
    }
    fn read_clear_to_send(&mut self) -> serialport::Result<bool> {
        unused()
    }
    fn read_data_set_ready(&mut self) -> serialport::Result<bool> {
        unused()
    }
    fn read_ring_indicator(&mut self) -> serialport::Result<bool> {
        unused()
    }
    fn read_carrier_detect(&mut self) -> serialport::Result<bool> {
        unused()
    }
    fn clear(&self, _: ClearBuffer) -> serialport::Result<()> {
        unused()
    }
    fn set_break(&self) -> serialport::Result<()> {
        unused()
    }
    fn clear_break(&self) -> serialport::Result<()> {
        unused()
    }
}

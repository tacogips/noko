//! Absolute deadline and cancellation-aware local engine socket I/O.
use std::{
    io::{self, Read, Write},
    os::unix::net::UnixStream,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

/// Shared execution cancellation and an absolute monotonic deadline.
#[derive(Clone)]
pub struct EngineIoControl {
    deadline: Instant,
    cancelled: Arc<AtomicBool>,
}
impl EngineIoControl {
    pub fn new(deadline: Instant) -> Self {
        Self {
            deadline,
            cancelled: Arc::new(AtomicBool::new(false)),
        }
    }
    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
    }
    fn remaining(&self) -> io::Result<Duration> {
        if self.cancelled.load(Ordering::Acquire) {
            return Err(io::Error::new(
                io::ErrorKind::ConnectionAborted,
                "engine execution cancelled",
            ));
        }
        let remaining = self
            .deadline
            .checked_duration_since(Instant::now())
            .filter(|d| !d.is_zero())
            .ok_or_else(|| io::Error::new(io::ErrorKind::TimedOut, "engine execution deadline"))?;
        Ok(remaining.min(Duration::from_millis(50)))
    }
    pub(super) fn check(&self) -> io::Result<()> {
        self.remaining().map(|_| ())
    }
}

pub(super) struct ControlledStream {
    stream: UnixStream,
    control: EngineIoControl,
}
impl ControlledStream {
    pub(super) fn new(stream: UnixStream, control: EngineIoControl) -> Self {
        Self { stream, control }
    }
    /// Read one bounded continuation without waiting indefinitely for output.
    pub(super) fn read_poll(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.stream
            .set_read_timeout(Some(self.control.remaining()?))?;
        let result = self.stream.read(buf);
        self.control.check()?;
        match result {
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::WouldBlock
                        | io::ErrorKind::TimedOut
                        | io::ErrorKind::Interrupted
                ) =>
            {
                Err(io::ErrorKind::WouldBlock.into())
            }
            other => other,
        }
    }
    pub(super) fn shutdown(&self, how: std::net::Shutdown) -> io::Result<()> {
        self.control.check()?;
        self.stream.shutdown(how)
    }
}
impl Read for ControlledStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            self.stream
                .set_read_timeout(Some(self.control.remaining()?))?;
            match self.stream.read(buf) {
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::WouldBlock
                            | io::ErrorKind::TimedOut
                            | io::ErrorKind::Interrupted
                    ) =>
                {
                    continue;
                }
                result => {
                    self.control.check()?;
                    return result;
                }
            }
        }
    }
}
impl Write for ControlledStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        loop {
            self.stream
                .set_write_timeout(Some(self.control.remaining()?))?;
            match self.stream.write(buf) {
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::WouldBlock
                            | io::ErrorKind::TimedOut
                            | io::ErrorKind::Interrupted
                    ) =>
                {
                    continue;
                }
                result => {
                    self.control.check()?;
                    return result;
                }
            }
        }
    }
    fn flush(&mut self) -> io::Result<()> {
        self.control.check()?;
        self.stream.flush()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::mpsc, thread};

    #[test]
    fn withheld_response_observes_cancellation() {
        let (client, server) = UnixStream::pair().unwrap();
        let control = EngineIoControl::new(Instant::now() + Duration::from_secs(5));
        let worker_control = control.clone();
        let (ready_tx, ready_rx) = mpsc::channel();
        let worker = thread::spawn(move || {
            let mut stream = ControlledStream::new(client, worker_control);
            ready_tx.send(()).unwrap();
            stream.read_to_end(&mut Vec::new()).unwrap_err().kind()
        });
        ready_rx.recv().unwrap();
        control.cancel();
        assert_eq!(worker.join().unwrap(), io::ErrorKind::ConnectionAborted);
        drop(server);
    }

    #[test]
    fn slow_response_cannot_extend_absolute_deadline() {
        let (client, mut server) = UnixStream::pair().unwrap();
        let control = EngineIoControl::new(Instant::now() + Duration::from_millis(180));
        let writer = thread::spawn(move || {
            for _ in 0..20 {
                if server.write_all(b"x").is_err() {
                    break;
                }
                thread::sleep(Duration::from_millis(30));
            }
        });
        let mut stream = ControlledStream::new(client, control);
        assert_eq!(
            stream.read_to_end(&mut Vec::new()).unwrap_err().kind(),
            io::ErrorKind::TimedOut
        );
        drop(stream);
        writer.join().unwrap();
    }
}

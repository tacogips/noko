//! Bounded, independently drained guest output streams.
use std::io::{self, Read};
use std::os::unix::net::UnixStream;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};
use std::thread::{self, JoinHandle};
use std::time::Duration;

#[derive(Clone, Default)]
pub struct AppleOutputCapture(Arc<Mutex<AppleOutputSnapshot>>);

#[derive(Clone, Default)]
pub struct AppleOutputSnapshot {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub limit_exceeded: bool,
    pub read_failed: bool,
}

impl AppleOutputCapture {
    pub(super) fn failed(&self) -> (bool, bool) {
        let state = self.0.lock().unwrap_or_else(|e| e.into_inner());
        (state.limit_exceeded, state.read_failed)
    }
    pub fn snapshot(&self) -> AppleOutputSnapshot {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

pub(super) struct Drains {
    stop: Arc<AtomicBool>,
    threads: Vec<JoinHandle<()>>,
    completed: std::sync::mpsc::Receiver<()>,
    capture: AppleOutputCapture,
}
impl Drains {
    pub fn new(
        stdout: UnixStream,
        stderr: UnixStream,
        limit: usize,
        capture: AppleOutputCapture,
    ) -> io::Result<Self> {
        stdout.set_read_timeout(Some(Duration::from_millis(20)))?;
        stderr.set_read_timeout(Some(Duration::from_millis(20)))?;
        let stop = Arc::new(AtomicBool::new(false));
        let (done, completed) = std::sync::mpsc::channel();
        let threads: io::Result<Vec<_>> = [stdout, stderr]
            .into_iter()
            .enumerate()
            .map(|(index, mut stream)| {
                let capture = capture.clone();
                let stop = stop.clone();
                let done = done.clone();
                thread::Builder::new().spawn(move || {
                    let mut buffer = [0; 8192];
                    while !stop.load(Ordering::Acquire) {
                        match stream.read(&mut buffer) {
                            Ok(0) => break,
                            Ok(n) => {
                                let mut state = capture.0.lock().unwrap_or_else(|e| e.into_inner());
                                let remaining = limit.saturating_sub(
                                    state.stdout.len().saturating_add(state.stderr.len()),
                                );
                                let bytes = if index == 0 {
                                    &mut state.stdout
                                } else {
                                    &mut state.stderr
                                };
                                let keep = n.min(remaining);
                                bytes.extend_from_slice(&buffer[..keep]);
                                if keep < n {
                                    state.limit_exceeded = true;
                                }
                            }
                            Err(e)
                                if matches!(
                                    e.kind(),
                                    io::ErrorKind::WouldBlock
                                        | io::ErrorKind::TimedOut
                                        | io::ErrorKind::Interrupted
                                ) => {}
                            Err(_) => {
                                capture
                                    .0
                                    .lock()
                                    .unwrap_or_else(|e| e.into_inner())
                                    .read_failed = true;
                                break;
                            }
                        }
                    }
                    let _ = done.send(());
                })
            })
            .collect();
        let threads = match threads {
            Ok(threads) => threads,
            Err(error) => {
                stop.store(true, Ordering::Release);
                return Err(error);
            }
        };
        Ok(Self {
            stop,
            threads,
            completed,
            capture,
        })
    }
}
impl Drains {
    pub fn finish(self) {
        let deadline = std::time::Instant::now() + Duration::from_millis(500);
        for _ in 0..2 {
            if self
                .completed
                .recv_timeout(deadline.saturating_duration_since(std::time::Instant::now()))
                .is_err()
            {
                self.capture
                    .0
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .read_failed = true;
                break;
            }
        }
    }
}
impl Drop for Drains {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        for thread in self.threads.drain(..) {
            let _ = thread.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn concurrent_streams_are_drained_and_combined_retention_is_bounded() {
        let (out, mut out_writer) = UnixStream::pair().unwrap();
        let (err, mut err_writer) = UnixStream::pair().unwrap();
        let capture = AppleOutputCapture::default();
        let drains = Drains::new(out, err, 4096, capture.clone()).unwrap();
        let a = thread::spawn(move || out_writer.write_all(&vec![b'a'; 131072]).unwrap());
        let b = thread::spawn(move || err_writer.write_all(&vec![b'b'; 131072]).unwrap());
        a.join().unwrap();
        b.join().unwrap();
        drains.finish();
        let result = capture.snapshot();
        assert_eq!(result.stdout.len() + result.stderr.len(), 4096);
        assert!(result.limit_exceeded);
        assert!(!result.read_failed);
        assert!(result.stdout.iter().all(|b| *b == b'a'));
        assert!(result.stderr.iter().all(|b| *b == b'b'));
    }

    #[test]
    fn stalled_stream_finishes_with_failure_and_bounded_wait() {
        let (out, _out_writer) = UnixStream::pair().unwrap();
        let (err, _err_writer) = UnixStream::pair().unwrap();
        let capture = AppleOutputCapture::default();
        let drains = Drains::new(out, err, 16, capture.clone()).unwrap();
        let before = std::time::Instant::now();
        drains.finish();
        assert!(before.elapsed() < Duration::from_secs(2));
        assert!(capture.snapshot().read_failed);
    }
}

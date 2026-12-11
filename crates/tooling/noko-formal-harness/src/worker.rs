//! A persistent, isolated oracle process.
use crate::protocol::{OracleError, OracleReply, OracleRequest, decode_reply, encode_request};
use std::{
    io::{BufRead, BufReader, Read, Write},
    path::Path,
    process::{Child, ChildStdin, Command, Stdio},
    sync::{
        Arc, Mutex,
        mpsc::{self, Receiver, RecvTimeoutError},
    },
    thread::{self, JoinHandle},
    time::Duration,
};

const STDERR_LIMIT: usize = 16 * 1024;

pub struct OracleWorker {
    child: Child,
    stdin: ChildStdin,
    replies: Receiver<std::io::Result<String>>,
    stderr: Arc<Mutex<Vec<u8>>>,
    readers: Vec<JoinHandle<()>>,
    timeout: Duration,
    poisoned: bool,
}
impl OracleWorker {
    pub fn spawn(path: &Path, args: &[String], timeout: Duration) -> Result<Self, OracleError> {
        let mut child = Command::new(path)
            .args(args)
            .env_clear()
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| OracleError::Protocol("missing child stdin".into()))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| OracleError::Protocol("missing child stdout".into()))?;
        let mut err = child
            .stderr
            .take()
            .ok_or_else(|| OracleError::Protocol("missing child stderr".into()))?;
        let (tx, replies) = mpsc::channel();
        let stdout_reader = thread::spawn(move || {
            let mut reader = BufReader::new(stdout);
            loop {
                let mut line = String::new();
                match reader.read_line(&mut line) {
                    Ok(0) => break,
                    Ok(_) => {
                        if !line.ends_with('\n') {
                            let _ = tx.send(Err(std::io::Error::new(
                                std::io::ErrorKind::UnexpectedEof,
                                "unterminated oracle reply",
                            )));
                            break;
                        }
                        if tx.send(Ok(line)).is_err() {
                            break;
                        }
                    }
                    Err(error) => {
                        let _ = tx.send(Err(error));
                        break;
                    }
                }
            }
        });
        let stderr = Arc::new(Mutex::new(Vec::new()));
        let sink = Arc::clone(&stderr);
        let stderr_reader = thread::spawn(move || {
            let mut buffer = [0; 4096];
            while let Ok(size) = err.read(&mut buffer) {
                if size == 0 {
                    break;
                }
                if let Ok(mut stored) = sink.lock() {
                    let remaining = STDERR_LIMIT.saturating_sub(stored.len());
                    stored.extend_from_slice(&buffer[..size.min(remaining)]);
                }
            }
        });
        Ok(Self {
            child,
            stdin,
            replies,
            stderr,
            readers: vec![stdout_reader, stderr_reader],
            timeout,
            poisoned: false,
        })
    }
    pub fn is_poisoned(&self) -> bool {
        self.poisoned
    }
    pub fn stderr(&self) -> Vec<u8> {
        self.stderr.lock().map(|v| v.clone()).unwrap_or_default()
    }
    fn poison(&mut self) {
        self.poisoned = true;
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
    pub fn request(&mut self, request: &OracleRequest) -> Result<OracleReply, OracleError> {
        if self.poisoned {
            return Err(OracleError::Poisoned);
        }
        let line = encode_request(request)?;
        let result = (|| {
            writeln!(self.stdin, "{line}")?;
            self.stdin.flush()?;
            let reply = match self.replies.recv_timeout(self.timeout) {
                Ok(line) => decode_reply(&line?)?,
                Err(RecvTimeoutError::Timeout) => return Err(OracleError::Timeout),
                Err(RecvTimeoutError::Disconnected) => {
                    return match self.child.try_wait()? {
                        Some(status) if !status.success() => Err(OracleError::Crash(status)),
                        _ => Err(OracleError::Eof),
                    };
                }
            };
            if reply.id() != request.id {
                return Err(OracleError::IdMismatch {
                    expected: request.id,
                    actual: reply.id(),
                });
            }
            Ok(reply)
        })();
        if result.is_err() {
            self.poison();
        }
        result
    }
}
impl Drop for OracleWorker {
    fn drop(&mut self) {
        self.poison();
        for reader in self.readers.drain(..) {
            let _ = reader.join();
        }
    }
}
